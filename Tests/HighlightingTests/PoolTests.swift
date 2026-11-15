import Foundation
import Git
import Synchronization
import Testing

@testable import Highlighting

@Suite struct PoolTests {
  static let samples: [(String, LanguageID?)] = [
    ("let x = 1\nfunc f() { return }\n", .swift),
    ("const a = Foo;\n// c\n", .javascript),
    ("def f():\n    return 'x'\n", .python),
    ("# T\n\n```rust\nfn main() {}\n```\n", .markdown),
    ("{\"a\": [1, 2]}\n", .json),
    ("plain text\n", nil),
  ]

  /// Distinct requests: each sample with a numbered comment, so every blob id differs.
  func requests(_ count: Int) -> [HighlightRequest] {
    (0..<count).map { index in
      let (text, language) = PoolTests.samples[index % PoolTests.samples.count]
      return HighlightRequest(content: content(text + "\n// \(index)\n"), language: language)
    }
  }

  func collect(_ stream: AsyncStream<HighlightResult>) async -> [HighlightResult] {
    var results: [HighlightResult] = []
    for await result in stream { results.append(result) }
    return results
  }

  @Test func everyRequestGetsExactlyOneResult() async {
    let requests = requests(120)
    let results = await collect(HighlightPool.run(requests, width: 8))
    #expect(results.count == requests.count)
    #expect(Set(results.map(\.key)) == Set(requests.map(\.key)))
    for result in results {
      let request = requests.first { $0.key == result.key }!
      #expect(result.text.lineCount == request.content.lineCount)
      #expect(result.outcome == (request.key.language == nil ? .unsupportedLanguage : .highlighted))
    }
  }

  @Test func oneWorkerFinishesRequestsInPriorityOrder() async {
    let requests = requests(12)
    let results = await collect(HighlightPool.run(requests, width: 1))
    #expect(results.map(\.key) == requests.map(\.key))
  }

  @Test func requestsWithTheSameKeyAreHighlightedOnceAndAnsweredEach() async {
    let one = requests(1)[0]
    let cache = HighlightCache()
    let results = await collect(HighlightPool.run([one, one, one], width: 4, cache: cache))
    #expect(results.count == 3)
    #expect(Set(results.map(\.key)) == [one.key])
    #expect(cache.count == 1)
  }

  @Test func cachedResultsComeFirstAndAreNotRecomputed() async {
    let cache = HighlightCache()
    let requests = requests(6)
    _ = await collect(HighlightPool.run(Array(requests[3...]), width: 2, cache: cache))
    #expect(cache.count == 3)
    let results = await collect(HighlightPool.run(requests, width: 1, cache: cache))
    #expect(results.map(\.key) == Array(requests[3...] + requests[..<3]).map(\.key))
  }

  @Test func anEmptyRequestListFinishesAtOnce() async {
    #expect(await collect(HighlightPool.run([], width: 4)).isEmpty)
  }

  /// Work that keeps a pool busy: each file runs to a 250 ms CPU limit.
  func hostileRequests(_ count: Int, tag: String) -> [HighlightRequest] {
    (0..<count).map { HighlightRequest(content: content(String(repeating: "[", count: 300_000) + "\(tag)\($0)"), language: .javascript) }
  }

  @Test func cancellingTheConsumerStopsTheWorkers() async throws {
    // A private executor, so other tests running at the same time cannot keep its threads busy.
    let executor = HighlightExecutor(threadCount: 4, name: "Test cancel")
    var options = HighlightOptions()
    options.cpuLimit = nil
    let requests = hostileRequests(32, tag: "cancel")
    let consumer = Task {
      var count = 0
      for await _ in HighlightPool.run(requests, width: 4, options: options, executor: executor) { count += 1 }
      return count
    }
    // Wait until the workers are running.
    while executor.runningJobs < 4 { try await Task.sleep(for: .milliseconds(5)) }
    consumer.cancel()
    #expect(await consumer.value < requests.count)
    // Each worker stops at its file's next progress callback, then its thread goes idle.
    for _ in 0..<500 where executor.runningJobs > 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(executor.runningJobs == 0)
    let settled = executor.completedJobs
    try await Task.sleep(for: .milliseconds(200))
    #expect(executor.completedJobs == settled, "workers kept running after cancellation")
  }

  /// Workers used to run on Swift's cooperative pool without suspending, so two streams held every
  /// `.userInitiated` cooperative thread and an unrelated task waited 24 seconds. They now run on
  /// ``HighlightExecutor``.
  @Test(.timeLimit(.minutes(1)))
  func twoStreamsDoNotDelayUserInitiatedTasks() async throws {
    var limited = HighlightOptions()
    limited.cpuLimit = .milliseconds(250)
    let options = limited
    let width = HighlightPool.defaultWidth
    let batches = (0..<2).map { hostileRequests(width * 3, tag: "s\($0)") }
    let delivered = Mutex([0, 0])
    let streams = batches.enumerated().map { index, requests in
      Task(priority: .userInitiated) {
        for await _ in HighlightPool.run(requests, width: width, options: options) {
          delivered.withLock { $0[index] += 1 }
        }
      }
    }
    defer { streams.forEach { $0.cancel() } }
    // Each stream has finished a file, so both streams' workers are busy.
    while delivered.withLock({ $0.contains(0) }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    let clock = ContinuousClock()
    for _ in 0..<5 {
      let start = clock.now
      let started = await Task.detached(priority: .userInitiated) { clock.now }.value
      #expect(started - start < .milliseconds(500), "a .userInitiated task waited \(started - start)")
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test func theLiveDependencyHighlights() async throws {
    let client = HighlightClient.liveValue
    let request = HighlightRequest(content: content("struct A {}\n"), language: client.language("A.swift", nil))
    let results = await collect(client.highlight([request]))
    #expect(results.map(\.outcome) == [.highlighted])
    #expect(results.first?.text.runs(line: 1).first?.style == .keyword)
  }
}

@Suite struct HighlightCacheTests {
  func result(_ seed: Int, lines: Int) -> HighlightResult {
    let id = ObjectID(String(format: "%040x", seed))
    let runs = (0..<lines).map { _ in [StyleRun(start: 0, length: 1, style: .keyword)] }
    return HighlightResult(
      key: HighlightKey(content: id, language: .swift), text: HighlightedText(lines: runs), outcome: .highlighted)
  }

  @Test func returnsWhatWasStored() {
    let cache = HighlightCache()
    let stored = result(1, lines: 3)
    cache.store(stored)
    #expect(cache.result(for: stored.key)?.text == stored.text)
    #expect(cache.result(for: HighlightKey(content: stored.key.content, language: .rust)) == nil)
  }

  @Test func evictsTheLeastRecentlyUsedWhenOverItsBudget() {
    let size = result(0, lines: 100).text.memoryBytes
    let cache = HighlightCache(byteLimit: size * 3 + size / 2)
    let (a, b, c, d) = (result(1, lines: 100), result(2, lines: 100), result(3, lines: 100), result(4, lines: 100))
    cache.store(a)
    cache.store(b)
    cache.store(c)
    _ = cache.result(for: a.key)  // a is now more recent than b
    cache.store(d)
    #expect(cache.result(for: b.key) == nil)
    #expect(cache.result(for: a.key) != nil)
    #expect(cache.result(for: d.key) != nil)
    #expect(cache.totalBytes <= cache.byteLimit)
  }
}

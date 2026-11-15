import Foundation
import Synchronization
import Testing

@testable import Git

@Suite struct RefreshPipelineTests {
  /// Records each job's start, and returns the previous document with its generation bumped.
  final class Jobs: Sendable {
    let starts = Mutex<[ContinuousClock.Instant]>([])
    let duration: Duration

    init(duration: Duration = .zero) {
      self.duration = duration
    }

    func run(_ previous: DiffDocument) async throws -> DocumentUpdate {
      starts.withLock { $0.append(.now) }
      try await Task.sleep(for: duration)
      var next = previous
      next.generation += 1
      return DocumentUpdate(
        document: next,
        mapping: RowMapping(fromGeneration: previous.generation, toGeneration: next.generation, fates: []))
    }

    var count: Int { starts.withLock { $0.count } }
  }

  let document = SampleDiff.document

  @Test func waitsForAChangeThenDelaysFromTheFirstEvent() async throws {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let jobs = Jobs()
    let refresher = LiveDocumentRefresher(changes: changes, delay: .milliseconds(200)) { try await jobs.run($0) }

    let waiting = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(jobs.count == 0)

    let first = ContinuousClock.now
    continuation.yield(RepositoryChange(time: first, paths: ["a"]))
    // A steady stream of writes does not postpone the job.
    for _ in 0..<5 {
      try await Task.sleep(for: .milliseconds(50))
      continuation.yield(RepositoryChange(time: .now, paths: ["a"]))
    }
    let update = try await waiting.value

    #expect(update.document.generation == document.generation + 1)
    let start = try #require(jobs.starts.withLock { $0.first })
    #expect(start - first >= .milliseconds(200))
    #expect(start - first < .milliseconds(450))
  }

  @Test func changesDuringAJobStartTheNextJobAtOnce() async throws {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let jobs = Jobs(duration: .milliseconds(300))
    let refresher = LiveDocumentRefresher(changes: changes, delay: .milliseconds(50)) { try await jobs.run($0) }

    continuation.yield(RepositoryChange(time: .now, paths: ["a"]))
    let firstJob = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(150))
    // Arrives while the first job runs. It neither cancels it nor starts a second one.
    continuation.yield(RepositoryChange(time: .now, paths: ["b"]))
    try await Task.sleep(for: .milliseconds(50))
    #expect(jobs.count == 1)
    let first = try await firstJob.value

    let asked = ContinuousClock.now
    let second = try await refresher.next(after: first.document)

    #expect(second.document.generation == document.generation + 2)
    let start = try #require(jobs.starts.withLock { $0.last })
    #expect(start - asked < .milliseconds(100))
    #expect(jobs.count == 2)
  }

  @Test func cancellingTheWaitingTaskStopsIt() async throws {
    let (changes, _) = AsyncStream.makeStream(of: RepositoryChange.self)
    let jobs = Jobs()
    let refresher = LiveDocumentRefresher(changes: changes) { try await jobs.run($0) }

    let waiting = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(50))
    waiting.cancel()

    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(jobs.count == 0)
  }

  @Test func endOfChangesEndsTheRefresher() async throws {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(changes: changes) { try await Jobs().run($0) }

    let waiting = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(50))
    continuation.finish()

    await #expect(throws: CancellationError.self) { try await waiting.value }
  }

  @Test func refreshesARealRepository() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\ntwo\n")
    try await repo.commitAll()
    try repo.write("a.txt", "one\ntwo\nthree\n")
    let repository = try await repo.locate()
    let cache = ContentCache()
    let initial = try await repo.load(cache: cache)
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let git = repo.git
    let refresher = LiveDocumentRefresher(changes: changes, delay: .milliseconds(10)) { previous in
      try await git.update(from: previous, in: repository, cache: cache)
    }

    try repo.write("a.txt", "one\ntwo\nthree\nfour\n")
    continuation.yield(RepositoryChange(time: .now, paths: ["a.txt"]))
    let update = try await refresher.next(after: initial)

    #expect(update.document.generation == 1)
    #expect(update.document.file("a.txt")?.new?.lineCount == 4)
    #expect(update.mapping.fates.filter { if case .same = $0 { true } else { false } }.count == initial.rows.count)
  }
}

@Suite(.serialized) struct RepositoryWatcherTests {
  /// Collects changes from a real FSEvents watcher on one task, so waiting never cancels the stream.
  final class Collector: Sendable {
    final class Received: Sendable {
      let changes = Mutex<[RepositoryChange]>([])
    }

    let received = Received()
    let task: Task<Void, Never>

    init(_ stream: AsyncStream<RepositoryChange>) {
      let received = received
      task = Task {
        for await change in stream { received.changes.withLock { $0.append(change) } }
      }
    }

    deinit { task.cancel() }

    /// Waits until a received change matches, or the time limit passes. Returns the matching paths.
    func wait(within limit: Duration, for matches: @Sendable ([String]) -> Bool) async -> [String]? {
      let deadline = ContinuousClock.now + limit
      while ContinuousClock.now < deadline {
        if let found = received.changes.withLock({ $0.map(\.paths).first(where: matches) }) { return found }
        try? await Task.sleep(for: .milliseconds(25))
      }
      return nil
    }

    func clear() { received.changes.withLock { $0.removeAll() } }
  }

  func watch(_ repo: TestRepository) async throws -> Collector {
    let repository = try await repo.locate()
    let git = repo.git
    let collector = Collector(RepositoryWatcher.changes(in: repository) { await git.notIgnored($0, in: repository) })
    // FSEvents needs a moment before it reports events.
    try await Task.sleep(for: .milliseconds(300))
    return collector
  }

  @Test func reportsWorkingTreeAndRefChangesButNotIgnoredFiles() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "*.log\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let collector = try await watch(repo)

    try repo.write("ignored.log", "noise\n")
    let unexpected = await collector.wait(within: .milliseconds(700)) { _ in true }
    #expect(unexpected == nil)

    try repo.write("a.txt", "changed\n")
    #expect(await collector.wait(within: .seconds(5)) { $0.contains("a.txt") } != nil)

    collector.clear()
    try await repo.run("commit", "-q", "-am", "next")
    let git = await collector.wait(within: .seconds(5)) { $0.contains { $0.hasPrefix(".git/refs/") } }
    #expect(git != nil)
    let all = collector.received.changes.withLock { $0.flatMap(\.paths) }
    #expect(!all.contains { $0.hasPrefix(".git/objects") || $0.hasPrefix(".git/logs") || $0.hasSuffix(".lock") })
  }

  @Test func classifiesGitPaths() async throws {
    let repository = Repository(
      topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .detached(commit: "0"),
      disablesFSMonitor: true)
    let (workingTree, git) = RepositoryWatcher.classify(
      [
        "/r/a.txt", "/r/.git/index", "/r/.git/index.lock", "/r/.git/refs/heads/main", "/r/.git/objects/ab/cd",
        "/r/.git/HEAD", "/r/.git/packed-refs", "/r/.git/logs/HEAD", "/r/sub/.git/index", "/elsewhere",
      ], repository: repository)
    #expect(workingTree == ["a.txt"])
    #expect(git == [".git/index", ".git/refs/heads/main", ".git/HEAD", ".git/packed-refs"])
  }
}

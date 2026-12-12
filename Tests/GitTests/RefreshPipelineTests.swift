import Foundation
import Synchronization
import Testing

@testable import Git

// These tests never guess how long something takes. They wait on state the code exposes: a call
// waiting, a change pending, a job started, a gate the test opens, or a watcher that has proved it is
// live. Time limits only bound how long a failing test runs.

/// Waits until `condition` holds. Records an issue if it does not hold within the limit.
func eventually(
  _ what: String,
  within limit: Duration = .seconds(60),
  sourceLocation: SourceLocation = #_sourceLocation,
  _ condition: () async -> Bool
) async {
  let deadline = ContinuousClock.now + limit
  while !(await condition()) {
    if ContinuousClock.now >= deadline {
      Issue.record("Timed out waiting until \(what)", sourceLocation: sourceLocation)
      return
    }
    try? await Task.sleep(for: .milliseconds(5))
  }
}

/// Holds jobs until the test opens it.
final class Gate: Sendable {
  private struct State {
    var isOpen = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  func open() {
    let waiters = state.withLock { state in
      state.isOpen = true
      defer { state.waiters = [] }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let isOpen = state.withLock { state in
        if !state.isOpen { state.waiters.append(continuation) }
        return state.isOpen
      }
      if isOpen { continuation.resume() }
    }
  }
}

struct Failure: Error {}

/// Jobs that behave as each test scripts them, recording when each one starts.
final class ScriptedJobs: Sendable {
  enum Behaviour: Sendable {
    case succeed
    case fail
    /// Waits at the gate, then succeeds.
    case block(Gate)
    /// Waits at the gate, then fails, as a job that a file caught mid-write breaks.
    case blockThenFail(Gate)
    /// Waits until cancelled, then fails with its own error, as git killed by a signal does.
    case failWhenCancelled
  }

  let behaviours = Mutex<[Behaviour]>([])
  let starts = Mutex<[ContinuousClock.Instant]>([])

  init(_ behaviours: [Behaviour] = []) {
    self.behaviours.withLock { $0 = behaviours }
  }

  func run(_ previous: DiffDocument) async throws -> DocumentUpdate {
    starts.withLock { $0.append(.now) }
    let behaviour = behaviours.withLock { $0.isEmpty ? .succeed : $0.removeFirst() }
    switch behaviour {
    case .succeed: break
    case .fail: throw Failure()
    case let .block(gate): await gate.wait()
    case let .blockThenFail(gate):
      await gate.wait()
      throw Failure()
    case .failWhenCancelled:
      try? await Task.sleep(for: .seconds(3_600))
      throw Failure()
    }
    var next = previous
    next.generation += 1
    return DocumentUpdate(
      document: next,
      mapping: RowMapping(fromGeneration: previous.generation, toGeneration: next.generation, fates: []))
  }

  var count: Int { starts.withLock { $0.count } }
}

@Suite(.timeLimit(.minutes(1))) struct RefreshPipelineTests {
  let document = SampleDiff.document

  func refresher(
    _ jobs: ScriptedJobs, delay: Duration = .milliseconds(20)
  ) -> (LiveDocumentRefresher, AsyncStream<RepositoryChange>.Continuation) {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    return (LiveDocumentRefresher(changes: changes, delay: delay) { try await jobs.run($0) }, continuation)
  }

  @Test func waitsForAChangeThenDelaysFromTheFirstEvent() async throws {
    let jobs = ScriptedJobs()
    let (refresher, changes) = refresher(jobs, delay: .milliseconds(200))

    let waiting = Task { try await refresher.next(after: document) }
    await eventually("the call waits for a change") { await refresher.isWaitingForChange }
    #expect(jobs.count == 0)

    let first = ContinuousClock.now
    changes.yield(RepositoryChange(time: first, paths: ["a"]))
    // Writes keep coming until the job starts. A delay timed from the last event would never start it,
    // and the test's time limit would fail it.
    while jobs.count == 0 {
      changes.yield(RepositoryChange(time: .now, paths: ["a"]))
      try await Task.sleep(for: .milliseconds(20))
    }
    let update = try await waiting.value

    #expect(update.document.generation == document.generation + 1)
    let start = try #require(jobs.starts.withLock { $0.first })
    #expect(start - first >= .milliseconds(200))
  }

  @Test func changesDuringAJobStartTheNextJobAtOnce() async throws {
    let gate = Gate()
    let jobs = ScriptedJobs([.block(gate)])
    let (refresher, changes) = refresher(jobs)

    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    let firstJob = Task { try await refresher.next(after: document) }
    await eventually("the first job starts") { jobs.count == 1 }
    // Arrives while the first job runs. It neither cancels it nor starts a second one.
    changes.yield(RepositoryChange(time: .now, paths: ["b"]))
    await eventually("the change is pending") { await refresher.hasPendingChange }
    #expect(jobs.count == 1)
    gate.open()
    let first = try await firstJob.value

    // No new change is sent: the pending one starts the next job.
    let second = try await refresher.next(after: first.document)

    #expect(second.document.generation == document.generation + 2)
    #expect(jobs.count == 2)
  }

  @Test func cancellingTheWaitingTaskStopsIt() async throws {
    let jobs = ScriptedJobs()
    let (refresher, _) = refresher(jobs)

    let waiting = Task { try await refresher.next(after: document) }
    await eventually("the call waits for a change") { await refresher.isWaitingForChange }
    waiting.cancel()

    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(jobs.count == 0)
  }

  @Test func endOfChangesEndsTheRefresher() async throws {
    let (refresher, changes) = refresher(ScriptedJobs())

    let waiting = Task { try await refresher.next(after: document) }
    await eventually("the call waits for a change") { await refresher.isWaitingForChange }
    changes.finish()

    // A distinct error, so a window can tell "the watcher stopped" from "I was closed".
    await #expect(throws: RefreshError.watcherStopped) { try await waiting.value }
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

/// The four contract rules in ``DocumentRefresher``.
@Suite(.timeLimit(.minutes(1))) struct RefreshContractTests {
  let document = SampleDiff.document

  func refresher(
    _ jobs: ScriptedJobs, delay: Duration = .milliseconds(20)
  ) -> (LiveDocumentRefresher, AsyncStream<RepositoryChange>.Continuation) {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    return (LiveDocumentRefresher(changes: changes, delay: delay) { try await jobs.run($0) }, continuation)
  }

  /// Rule 1: a change made before the first call is not lost.
  @Test func changesBeforeTheFirstCallCount() async throws {
    let jobs = ScriptedJobs()
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    await eventually("the change is pending") { await refresher.hasPendingChange }

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
  }

  /// Rule 2: a job that fails is retried once; an error that persists is thrown once, and the next call
  /// waits for the next change.
  @Test func errorsAreThrownOnceThenTheNextCallWaits() async throws {
    let jobs = ScriptedJobs([.fail, .fail])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    await #expect(throws: Failure.self) { try await refresher.next(after: document) }
    #expect(jobs.count == 2)

    let waiting = Task { try await refresher.next(after: document) }
    await eventually("the next call waits for a change") { await refresher.isWaitingForChange }
    #expect(jobs.count == 2)
    changes.yield(RepositoryChange(time: .now, paths: ["b"]))
    _ = try await waiting.value
    #expect(jobs.count == 3)
  }

  /// Paths changed after the document on screen are unseen until a document that covers them is on screen.
  @Test func unseenChangesLastUntilTheirDocumentIsShown() async throws {
    let gate = Gate()
    let jobs = ScriptedJobs([.block(gate)])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["b.txt", ".git/index", "a.txt"]))
    await eventually("the change is pending") { await refresher.hasPendingChange }
    // Git's own files are not changes the user reads.
    #expect(await refresher.unseenChanges().paths == ["a.txt", "b.txt"])

    // While the job runs, its document is not on screen, so its paths are still unseen.
    let running = Task { try await refresher.next(after: document) }
    await eventually("the job runs") { jobs.count == 1 }
    changes.yield(RepositoryChange(time: .now, paths: ["c.txt"]))
    await eventually("the later change is pending") { await refresher.hasPendingChange }
    #expect(await refresher.unseenChanges().paths == ["a.txt", "b.txt", "c.txt"])
    gate.open()
    let update = try await running.value
    #expect(await refresher.unseenChanges().paths == ["a.txt", "b.txt", "c.txt"])

    // Once the window shows that document and asks again, only the later change is unseen.
    let next = Task { try await refresher.next(after: update.document) }
    await eventually("the next job runs") { jobs.count == 2 }
    let second = try await next.value
    let last = Task { try await refresher.next(after: second.document) }
    await eventually("the refresher waits") { await refresher.isWaitingForChange }
    #expect(await refresher.unseenChanges().paths == [])
    last.cancel()
  }

  /// A rescan names no paths, so the unseen changes say others may have changed, until a document made
  /// after it is on screen.
  @Test func aRescanMayHideOtherChanges() async throws {
    let gate = Gate()
    let jobs = ScriptedJobs([.block(gate)])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a.txt"]))
    changes.yield(RepositoryChange(time: .now, paths: [], kind: .rescan))
    await eventually("the change is pending") { await refresher.hasPendingChange }
    await eventually("the rescan is recorded") { await refresher.unseenChanges().mayIncludeOthers }
    #expect(await refresher.unseenChanges() == UnseenChanges(paths: ["a.txt"], mayIncludeOthers: true))

    let running = Task { try await refresher.next(after: document) }
    await eventually("the job runs") { jobs.count == 1 }
    #expect(await refresher.unseenChanges().mayIncludeOthers)
    gate.open()
    let update = try await running.value
    let waiting = Task { try await refresher.next(after: update.document) }
    await eventually("the refresher waits") { await refresher.isWaitingForChange }
    #expect(await refresher.unseenChanges() == UnseenChanges())
    waiting.cancel()
  }

  /// A job whose document is never shown leaves its paths unseen.
  @Test func aFailedJobLeavesItsPathsUnseen() async throws {
    let jobs = ScriptedJobs([.fail, .fail])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a.txt"]))
    await #expect(throws: Failure.self) { try await refresher.next(after: document) }
    #expect(await refresher.unseenChanges().paths == ["a.txt"])
  }

  /// A transient failure, such as git reading a file mid-write, is retried before the window sees it.
  @Test func aTransientFailureIsRetried() async throws {
    let jobs = ScriptedJobs([.fail])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 2)
  }

  /// A job that fails while changes arrive runs again after them, without spending the retry.
  @Test func aFailureWithNewChangesRunsAgain() async throws {
    let gate = Gate()
    let jobs = ScriptedJobs([.blockThenFail(gate), .fail])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    let call = Task { try await refresher.next(after: document) }
    await eventually("the first job starts") { jobs.count == 1 }
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    await eventually("the new change is pending") { await refresher.hasPendingChange }
    gate.open()

    let update = try await call.value

    // The first failure saw a new change, so it ran again. That run failed alone, so it was retried.
    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 3)
  }

  /// Rule 3: cancelling a call during the delay keeps the change pending.
  @Test func cancellingDuringTheDelayKeepsTheChange() async throws {
    let jobs = ScriptedJobs()
    // A delay no test outlasts: the call is cancelled before or during it, never after.
    let (refresher, changes) = refresher(jobs, delay: .seconds(3_600))
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    await eventually("the change is pending") { await refresher.hasPendingChange }
    let first = Task { try await refresher.next(after: document) }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(jobs.count == 0)
    #expect(await refresher.hasPendingChange)

    await refresher.setDelay(.milliseconds(10))
    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 1)
  }

  /// Rule 3: a job cancelled part way runs again on the next call, and the cancelled call throws
  /// `CancellationError`, not the job's own failure.
  @Test func cancellingDuringAJobRunsItAgain() async throws {
    let jobs = ScriptedJobs([.failWhenCancelled])
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    let first = Task { try await refresher.next(after: document) }
    await eventually("the job starts") { jobs.count == 1 }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(jobs.count == 1)

    // No new change is sent: the cancelled job's change is still pending.
    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 2)
  }

  /// Rule 3: a restart, as SwiftUI's `.task` does, ends the old wait and keeps the refresher working.
  @Test func aNewCallReplacesACancelledWait() async throws {
    let jobs = ScriptedJobs()
    let (refresher, changes) = refresher(jobs)
    let first = Task { try await refresher.next(after: document) }
    await eventually("the first call waits") { await refresher.isWaitingForChange }
    first.cancel()
    let second = Task { try await refresher.next(after: document) }
    await #expect(throws: CancellationError.self) { try await first.value }
    // The first call has ended, so only the second can be waiting now.
    await eventually("the second call waits") { await refresher.isWaitingForChange }
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    let update = try await second.value

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 1)
  }

  /// Untracked files are copied when the window asks, before waiting, so evicting the shared cache before
  /// the first job does not lose their previous versions.
  @Test func untrackedFilesAreKeptBeforeTheFirstJob() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let notes = (1...30).map { "note \($0)" }
    try repo.write("notes.txt", notes.joined(separator: "\n") + "\n")
    let repository = try await repo.locate()
    let cache = ContentCache(byteLimit: 20_000)
    let document = try await repo.load(cache: cache)
    let blob = try #require(document.file("notes.txt")?.new?.blob)
    let untracked = UntrackedVersions()
    let git = repo.git
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(
      changes: changes, delay: .milliseconds(10), remember: { untracked.keep($0, from: cache) }
    ) { previous in
      try await git.update(from: previous, in: repository, cache: cache, untracked: untracked)
    }

    let call = Task { try await refresher.next(after: document) }
    // A waiting call has already kept its document's untracked files.
    await eventually("the call waits for a change") { await refresher.isWaitingForChange }
    for index in 0..<3 {
      let junk = Array(repeating: UInt8(ascii: "x"), count: 15_000 + index)
      cache.insert(FileContent(id: GitHash.blobID(junk), utf8: junk))
    }
    #expect(cache[blob] == nil)
    try repo.write("notes.txt", (["note 0"] + notes).joined(separator: "\n") + "\n")
    continuation.yield(RepositoryChange(time: .now, paths: ["notes.txt"]))
    let update = try await call.value

    #expect(update.fates(of: "notes.txt", previous: document).allSatisfy { $0.isSame })
  }

  /// Rule 4: each job resolves HEAD again, so a commit moves the base.
  @Test func eachJobResolvesHeadAgain() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    try repo.write("a.txt", (1...20).map { $0 == 5 ? "edited 5" : "line \($0)" }.joined(separator: "\n") + "\n")
    try repo.write("b.txt", "new\n")
    let cache = ContentCache()
    let previous = try await repo.load(cache: cache)
    try await repo.run("add", "a.txt")
    try await repo.run("commit", "-q", "-m", "move the base")

    let update = try await repo.refresh(previous, cache: cache)

    let head = try await repo.run("rev-parse", "HEAD")
    #expect(update.document.comparison.base == .commit(ObjectID(head)))
    #expect(update.document.file("a.txt") == nil)
    #expect(update.fates(of: "b.txt", previous: previous).allSatisfy { $0.isSame })
  }
}

@Suite(.timeLimit(.minutes(1))) struct RefreshErrorTests {
  @Test func aMovedRepositoryEndsRefreshing() async throws {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(changes: changes) { _ in
      Issue.record("No job should run")
      throw CancellationError()
    }
    continuation.yield(RepositoryChange(time: .now, paths: [], kind: .rootChanged))
    await eventually("the change is recorded") { await refresher.hasPendingChange }

    await #expect(throws: RefreshError.repositoryMoved) { try await refresher.next(after: SampleDiff.document) }
  }
}

/// Tests with real FSEvents. They share the watcher's global counters, so they run one at a time.
@Suite(.serialized, .timeLimit(.minutes(1))) struct RepositoryWatcherTests {
  /// What a real watcher reported and asked, collected on one task so waiting never cancels the stream.
  final class Watch: Sendable {
    let changes = Mutex<[RepositoryChange]>([])
    let ignoringCalls = Mutex(0)
    /// Directories asked about, and whether git tracks files under them.
    let tracked = Mutex<[String: Bool]>([:])
    let cache = Mutex<Set<String>>([])
    private let task = Mutex<Task<Void, Never>?>(nil)

    func collect(_ stream: AsyncStream<RepositoryChange>) {
      task.withLock {
        $0 = Task { [self] in
          for await change in stream { changes.withLock { $0.append(change) } }
        }
      }
    }

    func stop() { task.withLock { $0?.cancel() } }

    /// Waits until a reported change matches. Returns its paths, or nil after the limit.
    func wait(within limit: Duration, for matches: @Sendable ([String]) -> Bool) async -> [String]? {
      let deadline = ContinuousClock.now + limit
      while ContinuousClock.now < deadline {
        if let found = changes.withLock({ $0.map(\.paths).first(where: matches) }) { return found }
        try? await Task.sleep(for: .milliseconds(10))
      }
      return nil
    }

    func clear() {
      changes.withLock { $0.removeAll() }
      ignoringCalls.withLock { $0 = 0 }
    }

    var allPaths: [String] { changes.withLock { $0.flatMap(\.paths) } }
  }

  func watchStream(_ repo: TestRepository, _ watch: Watch) async throws -> AsyncStream<RepositoryChange> {
    let repository = try await repo.locate()
    let git = repo.git
    return RepositoryWatcher.changes(
      in: repository,
      ignoring: { paths in
        watch.ignoringCalls.withLock { $0 += 1 }
        return await git.ignored(paths, in: repository)
      },
      tracksFilesUnder: { directory in
        let tracks = await git.tracksFiles(under: directory, in: repository)
        watch.tracked.withLock { $0[directory] = tracks }
        return tracks
      },
      cacheChanged: { cache in watch.cache.withLock { $0 = cache } })
  }

  /// Starts a watcher and waits until it has reported a probe file, so it is known to be live.
  func watch(_ repo: TestRepository) async throws -> Watch {
    let watch = Watch()
    watch.collect(try await watchStream(repo, watch))
    try await waitUntilLive(repo, watch)
    return watch
  }

  /// FSEvents starts asynchronously. Writing a probe until it is reported proves events now arrive.
  func waitUntilLive(_ repo: TestRepository, _ watch: Watch) async throws {
    for attempt in 1...120 {
      try repo.write("watch-probe.txt", "\(attempt)\n")
      if await watch.wait(within: .milliseconds(500), for: { $0.contains("watch-probe.txt") }) != nil {
        watch.clear()
        return
      }
    }
    Issue.record("The watcher never reported its probe")
  }

  @Test func reportsWorkingTreeAndRefChangesButNotIgnoredFiles() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "*.log\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let watch = try await watch(repo)
    defer { watch.stop() }

    try repo.write("ignored.log", "noise\n")
    try repo.write("a.txt", "changed\n")
    #expect(await watch.wait(within: .seconds(30)) { $0.contains("a.txt") } != nil)
    // The ignored write came first, so had it been reported, it would be in by now.
    #expect(!watch.allPaths.contains("ignored.log"))

    watch.clear()
    try await repo.run("commit", "-q", "-am", "next")
    #expect(await watch.wait(within: .seconds(30)) { $0.contains { $0.hasPrefix(".git/refs/") } } != nil)
    #expect(
      !watch.allPaths.contains { $0.hasPrefix(".git/objects") || $0.hasPrefix(".git/logs") || $0.hasSuffix(".lock") })
  }

  /// A refresher released by its window stops its FSEvents stream and its filter work. Every git process
  /// the filter starts is awaited by its worker, which kills and reaps it when cancelled, so no worker left
  /// means no process left.
  @Test func shutdownLeavesNothingRunning() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let baselineStreams = RepositoryWatcher.activeStreams.load(ordering: .relaxed)
    let baselineWorkers = RepositoryWatcher.activeWorkers.load(ordering: .relaxed)
    do {
      let repository = try await repo.locate()
      let git = repo.git
      let changes = try await watchStream(repo, Watch())
      #expect(RepositoryWatcher.activeStreams.load(ordering: .relaxed) == baselineStreams + 1)
      let refresher = LiveDocumentRefresher(changes: changes) { previous in
        try await git.update(from: previous, in: repository, cache: ContentCache())
      }
      let document = try await repo.load()
      // Keep writing until a refresh arrives, which also proves the stream was live.
      let path = repo.path + "/a.txt"
      let writer = Task.detached {
        var count = 0
        while !Task.isCancelled {
          count += 1
          try? Data("\(count)\n".utf8).write(to: URL(fileURLWithPath: path))
          try? await Task.sleep(for: .milliseconds(50))
        }
      }
      _ = try await refresher.next(after: document)
      writer.cancel()
      _ = await writer.value
    }
    await eventually("the stream and its workers stop") {
      RepositoryWatcher.activeStreams.load(ordering: .relaxed) == baselineStreams
        && RepositoryWatcher.activeWorkers.load(ordering: .relaxed) == baselineWorkers
    }
  }

  /// A flood of ignored files must not hold back a real change, and must cost few git calls.
  @Test func ignoredFloodDoesNotBlockRealChanges() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "node_modules/\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let repository = try await repo.locate()
    let git = repo.git
    let cache = ContentCache()
    var document = try await repo.load(cache: cache)
    #expect(document.files.isEmpty)

    // Real files and git, but drive the callback boundary directly. Under load macOS can hold
    // the edit for longer than the entire filter budget before delivering it to the watcher.
    let paths = try (0..<20_000).map { index in
      let path = "node_modules/p\(index % 50)/f\(index).js"
      try repo.write(path, "x")
      return repository.topLevel + "/" + path
    }
    let batchSize = 32
    enum Flood { case cached, backlogged }
    for flood in [Flood.cached, .backlogged] {
      let watch = Watch()
      let gate = Gate()
      let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
      let filter = RepositoryWatcher.ChangeFilter(
        repository: repository, continuation: continuation,
        ignoring: { paths in
          watch.ignoringCalls.withLock { $0 += 1 }
          if flood == .backlogged { await gate.wait() }
          return await git.ignored(paths, in: repository)
        },
        tracksFilesUnder: { await git.tracksFiles(under: $0, in: repository) },
        cacheChanged: { cache in watch.cache.withLock { $0 = cache } })
      defer {
        gate.open()
        filter.stop()
        continuation.finish()
      }
      let refresher = LiveDocumentRefresher(changes: changes) { previous in
        try await git.update(from: previous, in: repository, cache: cache)
      }

      // Either let git warm the cache, or hold the first lookup while small batches overflow
      // the pending queue. In the latter case the edit must be covered by the pending rescan.
      filter.receive(paths: Array(paths.prefix(batchSize)), flags: [])
      switch flood {
      case .cached:
        await eventually("node_modules/ is cached", within: .seconds(30)) {
          watch.cache.withLock { $0.contains("node_modules/") }
        }
      case .backlogged:
        await eventually("the first lookup starts", within: .seconds(30)) {
          watch.ignoringCalls.withLock { $0 == 1 }
        }
      }
      for start in stride(from: batchSize, to: paths.count, by: batchSize) {
        filter.receive(paths: Array(paths[start...].prefix(batchSize)), flags: [])
      }
      let text = flood == .cached ? "changed\n" : "changed again\n"
      try repo.write("a.txt", text)
      filter.receive(paths: [repository.topLevel + "/a.txt"], flags: [])
      gate.open()

      await eventually("the \(flood) flood delivers a change", within: .seconds(30)) {
        await refresher.hasPendingChange
      }
      guard await refresher.hasPendingChange else { return }
      document = try await refresher.next(after: document).document
      let expected = flood == .cached ? UnseenChanges(paths: ["a.txt"]) : UnseenChanges(mayIncludeOthers: true)
      #expect(await refresher.unseenChanges() == expected)
      #expect(document.files.map(\.path) == ["a.txt"])
      #expect(document.files.first?.new?.blob == GitHash.blobID(Array(text.utf8)))
      #expect(watch.ignoringCalls.withLock { $0 } == (flood == .cached ? 2 : 1))
    }
  }

  /// A tracked file inside an ignored directory is still reported, because that directory is never cached.
  @Test func trackedFilesInIgnoredDirectoriesStillCount() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "vendor/\n")
    try repo.write("vendor/kept.js", "a\n")
    try await repo.run("add", "-f", "vendor/kept.js")
    try await repo.commitAll()
    let watch = try await watch(repo)
    defer { watch.stop() }

    let idle = RepositoryWatcher.activeWorkers.load(ordering: .relaxed)
    try repo.write("vendor/noise.js", "x")
    // git does not call a directory with tracked files ignored, and if it did, the tracked-file check would
    // keep it out of the cache. Either way, once the batch is filtered, vendor/ is not cached.
    await eventually("the batch is filtered") {
      watch.ignoringCalls.withLock { $0 } > 0 && RepositoryWatcher.activeWorkers.load(ordering: .relaxed) <= idle
    }
    #expect(!watch.cache.withLock { $0.contains("vendor/") })
    try repo.write("vendor/kept.js", "b\n")

    #expect(await watch.wait(within: .seconds(30)) { $0.contains("vendor/kept.js") } != nil)
  }

  /// A file under a cached ignored directory that becomes tracked is reported once the index changes.
  @Test func filesThatBecomeTrackedUnderIgnoredDirectoriesCount() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "vendor/\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let watch = try await watch(repo)
    defer { watch.stop() }

    try repo.write("vendor/lib.js", "one\n")
    await eventually("vendor/ is cached as ignored") { watch.cache.withLock { $0.contains("vendor/") } }
    try await repo.run("add", "-f", "vendor/lib.js")
    // The index event clears the cache before it is reported.
    #expect(await watch.wait(within: .seconds(30)) { $0.contains(".git/index") } != nil)
    #expect(watch.cache.withLock { $0.isEmpty })
    watch.clear()
    try repo.write("vendor/lib.js", "two\n")

    #expect(await watch.wait(within: .seconds(30)) { $0.contains("vendor/lib.js") } != nil)
  }

  /// The real pipeline with a writer that never stops: the reader still gets updates, so the time limit
  /// is never reached.
  @Test func aNeverStoppingWriterDoesNotStarveTheReader() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "0\n")
    try await repo.commitAll()
    let repository = try await repo.locate()
    let git = repo.git
    let cache = ContentCache()
    let refresher = LiveDocumentRefresher(changes: try await watchStream(repo, Watch())) { previous in
      try await git.update(from: previous, in: repository, cache: cache)
    }
    var document = try await repo.load(cache: cache)

    let path = repo.path + "/a.txt"
    let writer = Task.detached {
      var count = 1
      while !Task.isCancelled {
        try? Data("\(count)\n".utf8).write(to: URL(fileURLWithPath: path))
        count += 1
        try? await Task.sleep(for: .milliseconds(5))
      }
    }
    defer { writer.cancel() }

    for _ in 0..<5 {
      let update = try await refresher.next(after: document)
      #expect(update.mapping.fromGeneration == document.generation)
      document = update.document
    }

    #expect(document.generation == 5)
  }

  @Test(arguments: [
    FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs),
    FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped),
    FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped),
  ])
  func droppedEventsInvalidateIgnoredDirectories(flag: FSEventStreamEventFlags) async {
    let repository = Repository(
      topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .detached(commit: "0"),
      disablesFSMonitor: true)
    let (stream, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let watch = Watch()
    let filter = RepositoryWatcher.ChangeFilter(
      repository: repository, continuation: continuation,
      ignoring: { paths in paths.contains("prime.txt") ? ["vendor/"] : [] },
      tracksFilesUnder: { _ in false },
      cacheChanged: { cache in watch.cache.withLock { $0 = cache } })
    defer { filter.stop() }
    var iterator = stream.makeAsyncIterator()

    // A sibling in each batch makes the result observable even if the cache suppresses vendor/lib.js.
    filter.receive(paths: ["/r/vendor/lib.js", "/r/prime.txt"], flags: [])
    #expect(await iterator.next()?.paths == ["prime.txt"])
    #expect(watch.cache.withLock { $0.contains("vendor/") })

    // The event that made vendor/ visible was lost.
    filter.receive(paths: ["/r"], flags: [flag])
    #expect(await iterator.next()?.kind == .rescan)
    filter.receive(paths: ["/r/vendor/lib.js", "/r/a.txt"], flags: [])
    #expect(await iterator.next()?.paths == ["vendor/lib.js", "a.txt"])
  }

  @Test func rescansAndMovedRootsAreReported() async throws {
    let repository = Repository(
      topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .detached(commit: "0"),
      disablesFSMonitor: true)
    let (stream, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let filter = RepositoryWatcher.ChangeFilter(
      repository: repository, continuation: continuation, ignoring: { _ in [] }, tracksFilesUnder: { _ in false })
    var iterator = stream.makeAsyncIterator()

    filter.receive(paths: ["/r"], flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)])
    #expect(await iterator.next()?.kind == .rescan)
    filter.receive(paths: (0...RepositoryWatcher.backlogLimit).map { "/r/f\($0)" }, flags: [])
    #expect(await iterator.next()?.kind == .rescan)
    filter.receive(paths: ["/r"], flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)])
    #expect(await iterator.next()?.kind == .rootChanged)
    filter.stop()
  }

  @Test func classifiesLinkedWorktreePaths() {
    let repository = Repository(
      topLevel: "/wt", gitDirectory: "/main/.git/worktrees/wt", commonDirectory: "/main/.git",
      head: .detached(commit: "0"), disablesFSMonitor: true)
    // The same answer every time: no dependence on Set order.
    for _ in 0..<20 {
      let (workingTree, git) = RepositoryWatcher.classify(
        [
          "/wt/a.txt", "/main/.git/worktrees/wt/index", "/main/.git/worktrees/wt/HEAD", "/main/.git/index",
          "/main/.git/HEAD", "/main/.git/refs/heads/x", "/main/.git/packed-refs", "/main/.git/worktrees/other/index",
          "/main/a.txt",
        ], repository: repository)
      #expect(workingTree == ["a.txt"])
      #expect(git == [".git/index", ".git/HEAD", ".git/refs/heads/x", ".git/packed-refs"])
    }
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

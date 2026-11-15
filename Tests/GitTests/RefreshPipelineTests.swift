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
@Suite struct RefreshContractTests {
  struct Failure: Error {}

  /// A job that can be told to fail once, or to wait until cancelled.
  final class ScriptedJobs: Sendable {
    enum Behaviour: Sendable {
      case succeed, fail, hang
      /// Fails after a while, as a job that a mid-write file breaks.
      case failSlowly
      /// Waits, then fails with git's own error when cancelled, as git killed by a signal does.
      case hangThenFail
    }
    let behaviours = Mutex<[Behaviour]>([])
    let runs = Mutex(0)

    func run(_ previous: DiffDocument) async throws -> DocumentUpdate {
      runs.withLock { $0 += 1 }
      let behaviour = behaviours.withLock { $0.isEmpty ? .succeed : $0.removeFirst() }
      switch behaviour {
      case .fail: throw Failure()
      case .hang: try await Task.sleep(for: .seconds(60))
      case .failSlowly:
        try await Task.sleep(for: .milliseconds(200))
        throw Failure()
      case .hangThenFail:
        try? await Task.sleep(for: .seconds(60))
        throw Failure()
      case .succeed: break
      }
      var next = previous
      next.generation += 1
      return DocumentUpdate(
        document: next, mapping: RowMapping(fromGeneration: previous.generation, toGeneration: next.generation, fates: []))
    }

    var count: Int { runs.withLock { $0 } }
  }

  let document = SampleDiff.document

  func refresher(_ jobs: ScriptedJobs) -> (LiveDocumentRefresher, AsyncStream<RepositoryChange>.Continuation) {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    return (LiveDocumentRefresher(changes: changes, delay: .milliseconds(20)) { try await jobs.run($0) }, continuation)
  }

  /// Rule 1: a change made before the first call is not lost.
  @Test func changesBeforeTheFirstCallCount() async throws {
    let jobs = ScriptedJobs()
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    try await Task.sleep(for: .milliseconds(50))

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
  }

  /// Rule 2: a job that fails is retried once; an error that persists is thrown once, and the next call
  /// waits for the next change.
  @Test func errorsAreThrownOnceThenTheNextCallWaits() async throws {
    let jobs = ScriptedJobs()
    jobs.behaviours.withLock { $0 = [.fail, .fail] }
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    await #expect(throws: Failure.self) { try await refresher.next(after: document) }
    #expect(jobs.count == 2)

    let waiting = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(200))
    #expect(jobs.count == 2)
    changes.yield(RepositoryChange(time: .now, paths: ["b"]))
    _ = try await waiting.value
    #expect(jobs.count == 3)
  }

  /// A transient failure, such as git reading a file mid-write, is retried before the window sees it.
  @Test func aTransientFailureIsRetried() async throws {
    let jobs = ScriptedJobs()
    jobs.behaviours.withLock { $0 = [.fail] }
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 2)
  }

  /// A job that fails while changes arrive runs again after them, without spending the retry.
  @Test func aFailureWithNewChangesRunsAgain() async throws {
    let jobs = ScriptedJobs()
    jobs.behaviours.withLock { $0 = [.failSlowly, .fail] }
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    let call = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(100))
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))

    let update = try await call.value

    // The slow failure saw new changes, so it ran again; that run failed alone, so it was retried.
    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 3)
  }

  /// Rule 3: cancelling a call during the delay keeps the change pending.
  @Test func cancellingDuringTheDelayKeepsTheChange() async throws {
    let jobs = ScriptedJobs()
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(changes: changes, delay: .milliseconds(300)) { try await jobs.run($0) }
    continuation.yield(RepositoryChange(time: .now, paths: ["a"]))
    let first = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(100))
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 1)
  }

  /// Rule 3: a job cancelled part way runs again on the next call.
  @Test func cancellingDuringAJobRunsItAgain() async throws {
    let jobs = ScriptedJobs()
    jobs.behaviours.withLock { $0 = [.hangThenFail] }
    let (refresher, changes) = refresher(jobs)
    changes.yield(RepositoryChange(time: .now, paths: ["a"]))
    let first = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(150))
    #expect(jobs.count == 1)
    first.cancel()
    // Not the job's own failure: git killed by the cancellation is not the caller's concern.
    await #expect(throws: CancellationError.self) { try await first.value }

    let update = try await refresher.next(after: document)

    #expect(update.document.generation == document.generation + 1)
    #expect(jobs.count == 2)
  }

  /// Rule 3: a restart, as SwiftUI's `.task` does, ends the old wait and keeps the refresher working.
  @Test func aNewCallReplacesACancelledWait() async throws {
    let jobs = ScriptedJobs()
    let (refresher, changes) = refresher(jobs)
    let first = Task { try await refresher.next(after: document) }
    try await Task.sleep(for: .milliseconds(50))
    first.cancel()
    let second = Task { try await refresher.next(after: document) }
    await #expect(throws: CancellationError.self) { try await first.value }
    try await Task.sleep(for: .milliseconds(50))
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
    try await Task.sleep(for: .milliseconds(100))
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

@Suite struct RefreshErrorTests {
  @Test func aMovedRepositoryEndsRefreshing() async throws {
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(changes: changes) { _ in
      Issue.record("No job should run")
      throw CancellationError()
    }
    continuation.yield(RepositoryChange(time: .now, paths: [], kind: .rootChanged))
    try await Task.sleep(for: .milliseconds(50))

    await #expect(throws: RefreshError.repositoryMoved) { try await refresher.next(after: SampleDiff.document) }
  }
}

/// The real pipeline with a writer that never stops: the reader still gets updates.
@Suite(.serialized) struct ContinuousWriterTests {
  @Test func aNeverStoppingWriterDoesNotStarveTheReader() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "0\n")
    try await repo.commitAll()
    let repository = try await repo.locate()
    let git = repo.git
    let cache = ContentCache()
    let changes = RepositoryWatcher.changes(
      in: repository, ignoring: { await git.ignored($0, in: repository) },
      tracksFilesUnder: { await git.tracksFiles(under: $0, in: repository) })
    let refresher = LiveDocumentRefresher(changes: changes) { previous in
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

    let start = ContinuousClock.now
    for _ in 0..<5 {
      let update = try await refresher.next(after: document)
      #expect(update.mapping.fromGeneration == document.generation)
      document = update.document
    }
    writer.cancel()

    #expect(document.generation == 5)
    #expect(start.duration(to: .now) < .seconds(10))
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
    let collector = Collector(
      RepositoryWatcher.changes(
        in: repository, ignoring: { await git.ignored($0, in: repository) },
        tracksFilesUnder: { await git.tracksFiles(under: $0, in: repository) }))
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

  /// A refresher released by its window stops its FSEvents stream and its filter work.
  @Test func shutdownLeavesNothingRunning() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let baseline = RepositoryWatcher.activeStreams.load(ordering: .relaxed)
    do {
      let repository = try await repo.locate()
      let git = repo.git
      let changes = RepositoryWatcher.changes(
        in: repository, ignoring: { await git.ignored($0, in: repository) },
        tracksFilesUnder: { await git.tracksFiles(under: $0, in: repository) })
      #expect(RepositoryWatcher.activeStreams.load(ordering: .relaxed) == baseline + 1)
      let refresher = LiveDocumentRefresher(changes: changes) { previous in
        try await git.update(from: previous, in: repository, cache: ContentCache())
      }
      let document = try await repo.load()
      try repo.write("a.txt", "b\n")
      _ = try await refresher.next(after: document)
    }
    let deadline = ContinuousClock.now + .seconds(3)
    while RepositoryWatcher.activeStreams.load(ordering: .relaxed) != baseline, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(RepositoryWatcher.activeStreams.load(ordering: .relaxed) == baseline)
    #expect(childProcesses().isEmpty, "Left running: \(childProcesses())")
  }

  /// This process's children, by pid.
  func childProcesses() -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 256)
    let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    return count > 0 ? Array(pids.prefix(Int(count))) : []
  }

  /// A flood of ignored files must not hold back a real change, and must cost few git calls.
  @Test func ignoredFloodDoesNotBlockRealChanges() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "node_modules/\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let repository = try await repo.locate()
    let git = repo.git
    let calls = Mutex(0)
    let collector = Collector(
      RepositoryWatcher.changes(
        in: repository,
        ignoring: { paths in
          calls.withLock { $0 += 1 }
          return await git.ignored(paths, in: repository)
        },
        tracksFilesUnder: { await git.tracksFiles(under: $0, in: repository) }))
    try await Task.sleep(for: .milliseconds(300))

    for index in 0..<20_000 { try repo.write("node_modules/p\(index % 50)/f\(index).js", "x") }
    try repo.write("a.txt", "changed\n")

    #expect(await collector.wait(within: .seconds(10)) { $0.contains("a.txt") } != nil)
    let all = collector.received.changes.withLock { $0.flatMap(\.paths) }
    #expect(!all.contains { $0.hasPrefix("node_modules/") })
    #expect(calls.withLock { $0 } < 30)
  }

  /// A tracked file inside an ignored directory is still reported, because that directory is never cached.
  @Test func trackedFilesInIgnoredDirectoriesStillCount() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "vendor/\n")
    try repo.write("vendor/kept.js", "a\n")
    try await repo.run("add", "-f", "vendor/kept.js")
    try await repo.commitAll()
    let collector = try await watch(repo)

    try repo.write("vendor/noise.js", "x")
    try await Task.sleep(for: .milliseconds(500))
    try repo.write("vendor/kept.js", "b\n")

    #expect(await collector.wait(within: .seconds(5)) { $0.contains("vendor/kept.js") } != nil)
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

  /// A file under a cached ignored directory that becomes tracked is reported once the index changes.
  @Test func filesThatBecomeTrackedUnderIgnoredDirectoriesCount() async throws {
    let repo = try await TestRepository()
    try repo.write(".gitignore", "vendor/\n")
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let collector = try await watch(repo)

    try repo.write("vendor/lib.js", "one\n")
    // Long enough for vendor/ to be asked about and cached as ignored.
    try await Task.sleep(for: .milliseconds(700))
    try await repo.run("add", "-f", "vendor/lib.js")
    try await Task.sleep(for: .milliseconds(700))
    collector.clear()
    try repo.write("vendor/lib.js", "two\n")

    #expect(await collector.wait(within: .seconds(5)) { $0.contains("vendor/lib.js") } != nil)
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

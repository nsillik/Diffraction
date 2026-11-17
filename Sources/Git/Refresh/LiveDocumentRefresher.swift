import Dependencies
import Foundation
import Synchronization

/// The refresh pipeline: waits for changes, then builds the next document and maps its rows.
///
/// It follows every rule of ``DocumentRefresher``. It watches from the moment it is created, so a window
/// creates it before loading its first document. Each job loads the next document following the previous
/// one, which resolves `HEAD` again.
public actor LiveDocumentRefresher: DocumentRefresher {
  /// How long after the first change of a burst a job starts.
  public private(set) var delay: Duration
  private let update: @Sendable (_ previous: DiffDocument) async throws -> DocumentUpdate
  private let remember: (@Sendable (_ document: DiffDocument) -> Void)?
  /// Holds the blobs of the document on screen, so superseded working-tree versions leave the caches.
  private let retention: ContentRetention?
  private let holder: ContentRetention.Holder?
  /// When the first change not yet covered by a job arrived. Non-nil means a job is due.
  private var firstPending: ContinuousClock.Instant?
  /// Working-tree paths of changes no job covers yet.
  private var pendingPaths: Set<String> = []
  /// Paths the latest job covered, until its document is the one on screen.
  private var jobPaths: Set<String> = []
  /// Whether a rescan, which names no paths, is pending or covered by the latest job.
  private var pendingRescan = false
  private var jobRescan = false
  private var streamEnded = false
  private var repositoryMoved = false
  private var waiter: Waiter?
  private var nextWaiterID = 0
  private let consumer = ConsumerTask()

  public init(
    changes: AsyncStream<RepositoryChange>,
    delay: Duration = .milliseconds(30),
    remember: (@Sendable (_ document: DiffDocument) -> Void)? = nil,
    retention: ContentRetention? = nil,
    update: @escaping @Sendable (_ previous: DiffDocument) async throws -> DocumentUpdate
  ) {
    self.delay = delay
    self.update = update
    self.remember = remember
    self.retention = retention
    self.holder = retention?.makeHolder()
    consumer.start { [weak self] in
      for await change in changes {
        guard let self else { return }
        await self.record(change)
      }
      await self?.endOfChanges()
    }
  }

  deinit {
    consumer.cancel()
    if let retention, let holder { retention.release(holder) }
  }

  public func next(after document: DiffDocument) async throws -> DocumentUpdate {
    // A second caller replaces the first, whose wait ends. SwiftUI's `.task` can restart before the
    // cancelled call has finished unwinding.
    cancelWaiter(nil)
    // Before waiting: what the job will need from this document, such as its untracked files, must not
    // depend on a shared cache that can be evicted meanwhile.
    remember?(document)
    // The document given is on screen, so the job that built it covered changes the user can now see.
    jobPaths = []
    jobRescan = false
    // The document passed in is the one on screen: what it shows stays, and what the window showed before
    // and no longer does can leave the caches.
    if let retention, let holder { retention.hold(document.blobs, by: holder) }
    if repositoryMoved { throw RefreshError.repositoryMoved }
    if firstPending == nil {
      if streamEnded { throw RefreshError.watcherStopped }
      try await waitForChange()
    }
    var attempts = 0
    var retried = false
    while true {
      if repositoryMoved { throw RefreshError.repositoryMoved }
      guard let first = firstPending else { throw RefreshError.watcherStopped }
      // Timed from the first change, so a stream of writes cannot postpone the job forever. Cancelling
      // here leaves the change pending.
      try await Task.sleep(until: first + delay, clock: .continuous)
      // Changes from here on are not covered by this job, and make the next call start at once.
      firstPending = nil
      jobPaths.formUnion(pendingPaths)
      pendingPaths = []
      jobRescan = jobRescan || pendingRescan
      pendingRescan = false
      do {
        return try await update(document)
      } catch {
        // A cancelled job keeps its change, and the next call runs it again. Git killed by the
        // cancellation reports its own failure, which is not the caller's concern.
        if error is CancellationError || Task.isCancelled {
          firstPending = min(firstPending ?? first, first)
          returnJobPaths()
          throw CancellationError()
        }
        attempts += 1
        if attempts >= Self.maximumAttempts {
          returnJobPaths()
          throw error
        }
        // A file caught mid-write can fail git. If changes arrived during the job, run again after them.
        if firstPending != nil { continue }
        // Otherwise retry once, after a pause, before the window sees the error.
        guard !retried else {
          returnJobPaths()
          throw error
        }
        retried = true
        try await Task.sleep(for: Self.retryPause)
        firstPending = .now
      }
    }
  }

  // Async, so that it, not the protocol's default, answers callers and the protocol alike.
  public func unseenChanges() async -> UnseenChanges {
    UnseenChanges(paths: pendingPaths.union(jobPaths).sorted(), mayIncludeOthers: pendingRescan || jobRescan)
  }

  /// A job whose document will not be shown leaves its paths unseen.
  private func returnJobPaths() {
    pendingPaths.formUnion(jobPaths)
    jobPaths = []
    pendingRescan = pendingRescan || jobRescan
    jobRescan = false
  }

  /// Changes the delay for later jobs. For tests.
  func setDelay(_ delay: Duration) {
    self.delay = delay
  }

  /// Whether a change is waiting for a job. Tests wait on this rather than on time.
  var hasPendingChange: Bool { firstPending != nil }

  /// Whether a call is waiting for a change. Tests wait on this rather than on time.
  var isWaitingForChange: Bool { waiter != nil }

  /// Jobs one call runs at most before it throws, when every attempt fails.
  static let maximumAttempts = 5
  static let retryPause = Duration.milliseconds(100)

  private func record(_ change: RepositoryChange) {
    if change.kind == .rootChanged { repositoryMoved = true }
    // Git's own state, such as the index, is not a file the user reads.
    pendingPaths.formUnion(change.paths.filter { !$0.hasPrefix(".git/") && $0 != ".git" })
    if change.kind == .rescan { pendingRescan = true }
    if firstPending == nil { firstPending = change.time }
    waiter?.continuation.resume()
    waiter = nil
  }

  private func endOfChanges() {
    streamEnded = true
    waiter?.continuation.resume(throwing: RefreshError.watcherStopped)
    waiter = nil
  }

  private func waitForChange() async throws {
    nextWaiterID += 1
    let id = nextWaiterID
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
        } else {
          waiter = Waiter(id: id, continuation: continuation)
        }
      }
    } onCancel: {
      Task { await self.cancelWaiter(id) }
    }
  }

  /// Ends a wait with a cancellation error: the one with this id, or whichever is waiting when nil.
  /// Pending changes are untouched.
  private func cancelWaiter(_ id: Int?) {
    guard let waiter, id == nil || waiter.id == id else { return }
    waiter.continuation.resume(throwing: CancellationError())
    self.waiter = nil
  }

  private struct Waiter {
    var id: Int
    var continuation: CheckedContinuation<Void, any Error>
  }

  /// Holds the task that reads changes, so the refresher can stop it when released.
  private final class ConsumerTask: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func start(_ body: @escaping @Sendable @concurrent () async -> Void) {
      task.withLock { $0 = Task(operation: body) }
    }

    func cancel() {
      task.withLock { $0?.cancel() }
    }
  }
}

/// Why a refresher stopped refreshing, as opposed to the caller cancelling it.
public enum RefreshError: Error, Equatable, Sendable, LocalizedError {
  /// The watcher stopped reporting changes.
  case watcherStopped
  /// The repository's folder was moved or deleted.
  case repositoryMoved

  public var errorDescription: String? {
    switch self {
    case .watcherStopped: "Diffraction stopped watching this repository for changes."
    case .repositoryMoved: "The repository was moved or deleted."
    }
  }
}

/// The previous versions of a window's untracked files, kept by its refresher.
///
/// An untracked file's previous version cannot be read again once the file changes, so it is kept here
/// rather than only in the shared cache, which another window's large diff can evict. It holds the
/// untracked text files of the latest document only, which the untracked byte budget bounds.
public final class UntrackedVersions: Sendable {
  private let contents = Mutex<[ObjectID: FileContent]>([:])

  public init() {}

  subscript(id: ObjectID) -> FileContent? { contents.withLock { $0[id] } }

  /// Keeps exactly the untracked text files of `document` that the cache or `extra` still holds.
  func keep(_ document: DiffDocument, from cache: ContentCache) {
    let kept = contents.withLock { $0 }
    var next: [ObjectID: FileContent] = [:]
    for file in document.files where file.isUntracked && file.isText {
      guard let blob = file.new?.blob, let content = kept[blob] ?? cache[blob] else { continue }
      next[blob] = content
    }
    contents.withLock { $0 = next }
  }

  var count: Int { contents.withLock { $0.count } }
}

extension Git {
  /// Loads the next document of a comparison and maps the rows of `previous` onto it.
  ///
  /// The load follows `previous`, so it resolves the comparison again, `HEAD` included.
  public func update(
    from previous: DiffDocument,
    in repository: Repository,
    cache: ContentCache,
    untracked: UntrackedVersions = UntrackedVersions()
  ) async throws -> DocumentUpdate {
    untracked.keep(previous, from: cache)
    let next = try await loadDocument(
      previous.comparison.comparison, in: repository, following: previous, cache: cache)
    let update = try await RowMatcher.match(previous: previous, current: next) { document, file, side in
      let entry = document.files[file]
      if side == .new, entry.isUntracked, let blob = entry.new?.blob, let kept = untracked[blob] { return kept }
      // A side that cannot be read is not mapped, so its rows count as changed or gone.
      return try? await self.content(
        ContentRequest(comparison: document.comparison, file: entry, side: side), in: repository, cache: cache)
    }
    untracked.keep(update.document, from: cache)
    return update
  }
}

extension RefreshClient {
  /// Watches the repository and refreshes through git, sharing ``DiffClient``'s content cache. Each
  /// refresher keeps its own copy of its window's untracked files.
  public static var live: RefreshClient {
    RefreshClient { repository, _ in
      @Dependency(\.repositoryWatcher) var watcher
      @Dependency(\.tools) var tools
      let cache = DiffClient.sharedCache
      let untracked = UntrackedVersions()
      return LiveDocumentRefresher(
        changes: watcher.changes(repository), remember: { untracked.keep($0, from: cache) }, retention: .shared
      ) { previous in
        try await Git(tools: tools.environment()).update(
          from: previous, in: repository, cache: cache, untracked: untracked)
      }
    }
  }
}

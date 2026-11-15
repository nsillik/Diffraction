import Dependencies
import Foundation
import Synchronization

/// The refresh pipeline: waits for changes, then builds the next document and maps its rows.
///
/// The rules come from docs/tech-stack.md, "Row identity and live refresh". The window drives it by
/// calling ``next(after:)`` once per update, which keeps one job running at a time.
public actor LiveDocumentRefresher: DocumentRefresher {
  /// How long after the first change of a burst a job starts.
  public let delay: Duration
  private let update: @Sendable (_ previous: DiffDocument) async throws -> DocumentUpdate
  /// When the first change not yet covered by a job arrived. Non-nil means a job is due.
  private var firstPending: ContinuousClock.Instant?
  private var streamEnded = false
  private var waiter: CheckedContinuation<Void, any Error>?
  private let consumer = ConsumerTask()

  public init(
    changes: AsyncStream<RepositoryChange>,
    delay: Duration = .milliseconds(30),
    update: @escaping @Sendable (_ previous: DiffDocument) async throws -> DocumentUpdate
  ) {
    self.delay = delay
    self.update = update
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
  }

  public func next(after document: DiffDocument) async throws -> DocumentUpdate {
    precondition(waiter == nil, "Only one caller may wait for the next document")
    if firstPending == nil {
      if streamEnded { throw CancellationError() }
      try await waitForChange()
    }
    guard let first = firstPending else { throw CancellationError() }
    // Timed from the first change, so a stream of writes cannot postpone the job forever.
    try await Task.sleep(until: first + delay, clock: .continuous)
    // Changes from here on are not covered by this job, and make the next call start at once.
    firstPending = nil
    return try await update(document)
  }

  private func record(_ change: RepositoryChange) {
    if firstPending == nil { firstPending = change.time }
    waiter?.resume()
    waiter = nil
  }

  private func endOfChanges() {
    streamEnded = true
    waiter?.resume(throwing: CancellationError())
    waiter = nil
  }

  private func waitForChange() async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
        } else {
          waiter = continuation
        }
      }
    } onCancel: {
      Task { await self.cancelWaiter() }
    }
  }

  private func cancelWaiter() {
    waiter?.resume(throwing: CancellationError())
    waiter = nil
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

extension Git {
  /// Loads the next document of a comparison and maps the rows of `previous` onto it.
  public func update(
    from previous: DiffDocument,
    in repository: Repository,
    cache: ContentCache
  ) async throws -> DocumentUpdate {
    let next = try await loadDocument(
      previous.comparison.comparison, in: repository, generation: previous.generation + 1,
      firstRowID: previous.nextRowID, cache: cache)
    return try await RowMatcher.match(previous: previous, current: next) { document, file, side in
      // A side that cannot be read is not mapped, so its rows count as changed or gone.
      try? await self.content(
        ContentRequest(comparison: document.comparison, file: document.files[file], side: side), in: repository,
        cache: cache)
    }
  }
}

extension RefreshClient {
  /// Watches the repository and refreshes through git, sharing ``DiffClient``'s content cache.
  public static var live: RefreshClient {
    RefreshClient { repository, _ in
      @Dependency(\.repositoryWatcher) var watcher
      @Dependency(\.tools) var tools
      let cache = DiffClient.sharedCache
      return LiveDocumentRefresher(changes: watcher.changes(repository)) { previous in
        try await Git(tools: tools.environment()).update(from: previous, in: repository, cache: cache)
      }
    }
  }
}

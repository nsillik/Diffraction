import Dependencies
import Foundation

// The live-refresh contract (see docs/diff-model.md, "Refresh").

/// What happened to one row of the previous document.
public enum RowFate: Hashable, Sendable {
  /// The row shows the same lines, with the same shape, at this index of the new document. It keeps its id.
  /// Its line numbers may still differ, so the view redraws it if they do.
  case same(Int)
  /// Part of the row survives, or it is now hidden in a collapsed region. This is the row that shows it,
  /// with a fresh id.
  case changed(Int)
  /// Nothing of the row survives. These are the new rows of its nearest surviving neighbours, if any.
  case gone(before: Int?, after: Int?)

  /// The row in the new document, if the row survives.
  public var row: Int? {
    switch self {
    case let .same(row), let .changed(row): row
    case .gone: nil
    }
  }
}

/// How the rows of one document continue in the next.
public struct RowMapping: Sendable {
  /// The generation of the document the mapping starts from. The view applies the mapping only if that
  /// document is the one on screen.
  public var fromGeneration: Int
  public var toGeneration: Int
  /// One fate per row of the previous document, by its index.
  public var fates: [RowFate]
  /// For each previous file, by its index, where its old side continues. Nil when it left the diff.
  public var oldLinks: [FileLink?]
  /// For each previous file, by its index, where its new side continues, following renames.
  public var newLinks: [FileLink?]

  public init(
    fromGeneration: Int,
    toGeneration: Int,
    fates: [RowFate],
    oldLinks: [FileLink?] = [],
    newLinks: [FileLink?] = []
  ) {
    self.fromGeneration = fromGeneration
    self.toGeneration = toGeneration
    self.fates = fates
    self.oldLinks = oldLinks
    self.newLinks = newLinks
  }
}

/// A refreshed document and how its rows relate to the previous one.
///
/// The document's row ids already follow the mapping: rows that are ``RowFate/same(_:)`` keep their ids,
/// and every other row has an id the window has never seen.
public struct DocumentUpdate: Sendable {
  public var document: DiffDocument
  public var mapping: RowMapping

  public init(document: DiffDocument, mapping: RowMapping) {
    self.document = document
    self.mapping = mapping
  }
}

/// Keeps one window's document current as the repository changes.
///
/// The window calls ``next(after:)`` with the document on screen, applies the update it returns, and then
/// calls it again with the new document. That loop gives the rules in docs/tech-stack.md, "Row identity
/// and live refresh":
///
/// - One refresh job runs at a time, because the window asks for one update at a time.
/// - Changes that arrive during a job are remembered, and the next call starts a job at once.
/// - A job starts a short delay after the first change of a burst, not the last.
/// - New changes never cancel a running job. Cancelling the calling task does, for example when the
///   window closes.
/// - Every mapping starts from the document it was given, so it is never applied to another one.
///
/// Four more rules complete the contract (see docs/diff-model.md, "Refresh"):
///
/// 1. A window creates its refresher before it loads its first document. The refresher records changes
///    from the moment it exists, so a change made during the first load is not lost. Each call keeps what
///    the next job needs from the given document, such as its untracked files, before it waits.
/// 2. A job that fails runs again: after the changes that arrived during it, or else once more after a
///    short pause, because a file caught mid-write can fail git. An error that persists is thrown from
///    ``next(after:)`` once, and the next call waits for the next change.
/// 3. Cancelling the task that waits in ``next(after:)`` ends only that call, with `CancellationError`.
///    Pending changes are kept, and a job that was cancelled part way is run again by the next call.
/// 4. Every job resolves the comparison again, including `HEAD` for working-tree and staged comparisons.
///    A base that moves is mapped like any other change, through old-side line maps.
///
/// The refresher stops watching when it is released.
public protocol DocumentRefresher: Sendable {
  /// Waits for the repository to change, then returns the next document and its mapping from `document`.
  func next(after document: DiffDocument) async throws -> DocumentUpdate
  /// Working-tree paths that changed after the document on screen was computed: changes waiting for a job,
  /// and those a running job covers whose document is not on screen yet. A round records them, as edits the
  /// user had not seen when they sent it (see docs/agentic-features.md, "Consistency").
  func unseenChanges() async -> UnseenChanges
}

extension DocumentRefresher {
  public func unseenChanges() async -> UnseenChanges { UnseenChanges() }
}

/// Changes the document on screen does not show yet.
public struct UnseenChanges: Hashable, Sendable {
  /// Working-tree paths, sorted.
  public var paths: [String]
  /// Whether other paths may have changed too: the watcher asked for a rescan, as after dropped events or a
  /// backlog too large to filter, which names no paths.
  public var mayIncludeOthers: Bool

  public init(paths: [String] = [], mayIncludeOthers: Bool = false) {
    self.paths = paths
    self.mayIncludeOthers = mayIncludeOthers
  }
}

/// Starts a refresher for a window. The live value is ``LiveDocumentRefresher`` over FSEvents.
public struct RefreshClient: Sendable {
  public var refresher: @Sendable (_ repository: Repository, _ comparison: Comparison) -> any DocumentRefresher

  public init(refresher: @escaping @Sendable (_ repository: Repository, _ comparison: Comparison) -> any DocumentRefresher) {
    self.refresher = refresher
  }
}

extension RefreshClient: DependencyKey {
  public static var liveValue: RefreshClient { .live }
  public static var testValue: RefreshClient { unimplementedClient }

  /// Never refreshes: each call waits until its task is cancelled.
  public static var previewValue: RefreshClient {
    RefreshClient { _, _ in NeverRefreshes() }
  }

  private static var unimplementedClient: RefreshClient {
    RefreshClient { _, _ in
      reportIssue("RefreshClient.refresher is not implemented")
      return NeverRefreshes()
    }
  }
}

/// A refresher whose documents never change.
public struct NeverRefreshes: DocumentRefresher {
  public init() {}

  public func next(after document: DiffDocument) async throws -> DocumentUpdate {
    try await Task.sleep(for: .seconds(1 << 40))
    throw CancellationError()
  }
}

extension DependencyValues {
  public var refresh: RefreshClient {
    get { self[RefreshClient.self] }
    set { self[RefreshClient.self] = newValue }
  }
}

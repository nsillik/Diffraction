import Dependencies
import Foundation

// The live-refresh contract (see docs/diff-model.md, "Refresh"). The implementation follows in the next
// pull request. These types are published first so the diff view can be built against them.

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

  public init(fromGeneration: Int, toGeneration: Int, fates: [RowFate]) {
    self.fromGeneration = fromGeneration
    self.toGeneration = toGeneration
    self.fates = fates
  }

  /// Every previous row is gone. Used when a comparison's base moves, so nothing can be matched.
  public static func unmatched(from previous: DiffDocument, to next: DiffDocument) -> RowMapping {
    RowMapping(
      fromGeneration: previous.generation, toGeneration: next.generation,
      fates: Array(repeating: .gone(before: nil, after: nil), count: previous.rows.count))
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
public protocol DocumentRefresher: Sendable {
  /// Waits for the repository to change, then returns the next document and its mapping from `document`.
  func next(after document: DiffDocument) async throws -> DocumentUpdate
}

/// Starts a refresher for a window. The live value arrives with the refresh pipeline.
public struct RefreshClient: Sendable {
  public var refresher: @Sendable (_ repository: Repository, _ comparison: Comparison) -> any DocumentRefresher

  public init(refresher: @escaping @Sendable (_ repository: Repository, _ comparison: Comparison) -> any DocumentRefresher) {
    self.refresher = refresher
  }
}

extension RefreshClient: DependencyKey {
  public static var liveValue: RefreshClient { unimplementedClient }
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

import Dependencies
import Foundation

/// Loads diff documents and file content. The seam between the Git module and the diff viewer.
///
/// Both calls run off the main actor. Previews get ``sample``, and tests must set what they use.
public struct DiffClient: Sendable {
  /// Resolves a comparison and builds its document.
  public var document: @Sendable (_ repository: Repository, _ comparison: Comparison) async throws -> DiffDocument
  /// Loads the full text of one side of a file. Callers cache the result by ``FileContent/id``.
  public var content: @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> FileContent

  public init(
    document: @escaping @Sendable (_ repository: Repository, _ comparison: Comparison) async throws -> DiffDocument,
    content: @escaping @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> FileContent
  ) {
    self.document = document
    self.content = content
  }
}

/// A request for one side of one file of a document.
public struct ContentRequest: Hashable, Sendable {
  public var comparison: ResolvedComparison
  public var file: DiffFile
  public var side: DiffSide

  public init(comparison: ResolvedComparison, file: DiffFile, side: DiffSide) {
    self.comparison = comparison
    self.file = file
    self.side = side
  }
}

public enum DiffClientError: Error, Equatable, Sendable, LocalizedError {
  /// The file has no text on that side.
  case noContent(path: String, side: DiffSide)

  public var errorDescription: String? {
    switch self {
    case let .noContent(path, side): "\(path) has no \(side == .old ? "old" : "new") text to show."
    }
  }
}

extension DiffClient: DependencyKey {
  /// Runs git through the resolved tools. Content is cached by blob id across documents and windows.
  public static var liveValue: DiffClient {
    let cache = sharedCache
    return DiffClient(
      document: { repository, comparison in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).loadDocument(comparison, in: repository, cache: cache)
      },
      content: { repository, request in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).content(request, in: repository, cache: cache)
      }
    )
  }

  private static let sharedCache = ContentCache()

  public static var previewValue: DiffClient { .sample }

  public static var testValue: DiffClient {
    DiffClient(
      document: unimplemented("DiffClient.document", throwing: DiffClientUnimplemented()),
      content: unimplemented("DiffClient.content", throwing: DiffClientUnimplemented())
    )
  }

  /// Serves ``SampleDiff`` for every comparison, without running git.
  public static var sample: DiffClient {
    DiffClient(
      document: { _, _ in SampleDiff.document },
      content: { _, request in try SampleDiff.content(request.file, side: request.side) }
    )
  }
}

/// Thrown by an unimplemented client, after it reports an issue.
struct DiffClientUnimplemented: Error {}

extension DependencyValues {
  public var diff: DiffClient {
    get { self[DiffClient.self] }
    set { self[DiffClient.self] = newValue }
  }
}

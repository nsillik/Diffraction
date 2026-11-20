import Dependencies
import Foundation

/// Loads diff documents and file content. The seam between the Git module and the diff viewer.
///
/// Both calls run off the main actor. Previews get ``sample``, and tests must set what they use.
public struct DiffClient: Sendable {
  /// Resolves a comparison and builds its document.
  ///
  /// `following` is the document the window showed before, if any. The new document continues from it:
  /// its generation is one more, and its row ids start at the previous `nextRowID`, so generations and ids
  /// never repeat within a window. Pass nil only for a window's first document.
  public var document:
    @Sendable (_ repository: Repository, _ comparison: Comparison, _ following: DiffDocument?) async throws ->
      DiffDocument
  /// Loads the full text of one side of a file. Callers cache the result by ``FileContent/id``.
  public var content: @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> FileContent
  /// Loads one side of an image file's bytes, for the image diff.
  public var imageBytes: @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> Data

  public init(
    document:
      @escaping @Sendable (_ repository: Repository, _ comparison: Comparison, _ following: DiffDocument?) async throws
      -> DiffDocument,
    content: @escaping @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> FileContent,
    imageBytes: @escaping @Sendable (_ repository: Repository, _ request: ContentRequest) async throws -> Data = {
      _, request in throw DiffClientError.noContent(path: request.file.path, side: request.side)
    }
  ) {
    self.document = document
    self.content = content
    self.imageBytes = imageBytes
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
      document: { repository, comparison, following in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).loadDocument(
          comparison, in: repository, following: following, cache: cache)
      },
      content: { repository, request in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).content(request, in: repository, cache: cache)
      },
      imageBytes: { repository, request in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).imageBytes(request, in: repository)
      }
    )
  }

  static let sharedCache = ContentCache(retention: .shared)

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
      document: { _, _, following in SampleDiff.document(following: following) },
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

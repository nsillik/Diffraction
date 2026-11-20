import Foundation
import Git

/// Reads a document's text off the main actor, without the diff model.
///
/// The model keeps the text it loads, colours it, compares its words, and tells its view, which suits the
/// files near the viewport. Work that reads every changed file, such as rule 5 of re-anchoring, reads through
/// this instead, so it never wakes the view or keeps the text of files nobody looks at (issue #62). Text the
/// model had already loaded is used as it is, and the rest is read from git and kept by the caller, if anyone.
nonisolated public struct DiffTextReader: Sendable {
  let client: DiffClient
  let repository: Repository
  let comparison: ResolvedComparison
  let loaded: [ObjectID: FileContent]

  public init(client: DiffClient, repository: Repository, comparison: ResolvedComparison, loaded: [ObjectID: FileContent] = [:]) {
    self.client = client
    self.repository = repository
    self.comparison = comparison
    self.loaded = loaded
  }

  /// One side of a file, or nil if it cannot be read.
  @concurrent
  public func content(of file: DiffFile, side: DiffSide) async -> FileContent? {
    if let blob = file.side(side)?.blob, let content = loaded[blob] { return content }
    return try? await client.content(repository, ContentRequest(comparison: comparison, file: file, side: side))
  }
}

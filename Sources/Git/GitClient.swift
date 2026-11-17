import Dependencies
import Foundation

/// The git operations the app and CLI use, through Dependencies so tests can replace them.
///
/// The live value resolves `git` through ``ToolsClient`` on every call, so a missing git produces an
/// error that names it.
public struct GitClient: Sendable {
  public var locateRepository: @Sendable (_ path: String) async throws -> Repository
  public var changedFiles: @Sendable (_ repository: Repository, _ comparison: Comparison) async throws -> [ChangedFile]
  /// The commits a resolved range spans, oldest first, for stepping through them. Empty for anything that is
  /// not a range of commits.
  public var commits: @Sendable (_ repository: Repository, _ comparison: ResolvedComparison) async throws -> [CommitSummary]

  public init(
    locateRepository: @escaping @Sendable (_ path: String) async throws -> Repository,
    changedFiles: @escaping @Sendable (_ repository: Repository, _ comparison: Comparison) async throws -> [ChangedFile],
    commits: @escaping @Sendable (_ repository: Repository, _ comparison: ResolvedComparison) async throws -> [CommitSummary] = {
      _, _ in []
    }
  ) {
    self.locateRepository = locateRepository
    self.changedFiles = changedFiles
    self.commits = commits
  }
}

extension GitClient: DependencyKey {
  public static var liveValue: GitClient {
    GitClient(
      locateRepository: { path in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).locateRepository(at: path)
      },
      changedFiles: { repository, comparison in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).changedFiles(in: repository, comparison: comparison)
      },
      commits: { repository, comparison in
        @Dependency(\.tools) var tools
        return try await Git(tools: tools.environment()).commits(in: comparison, repository: repository)
      }
    )
  }
}

extension DependencyValues {
  public var git: GitClient {
    get { self[GitClient.self] }
    set { self[GitClient.self] = newValue }
  }
}

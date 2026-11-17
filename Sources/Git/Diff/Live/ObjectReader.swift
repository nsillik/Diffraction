import Foundation

/// Reads git objects through one long-lived `git cat-file`, which writes nothing.
///
/// With `objectDirectory`, git reads that folder first and the repository's own objects after it, as
/// alternates. That is how a review's snapshots are read: their new objects live in the review's folder,
/// and the objects they share with the base stay in the repository (see docs/agentic-features.md,
/// "Snapshots"). Close it when done. It also closes when released.
public final class ObjectReader: Sendable {
  private let catFile: CatFile

  public init(git: Git, repository: Repository, objectDirectory: URL? = nil) throws(GitError) {
    var git = git
    if let objectDirectory {
      let repositoryObjects = (repository.commonDirectory as NSString).appendingPathComponent("objects")
      git.additionalEnvironment["GIT_OBJECT_DIRECTORY"] = objectDirectory.path
      git.additionalEnvironment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = repositoryObjects
    }
    catFile = try CatFile(
      git: git, directory: repository.topLevel, disablesFSMonitor: true)
  }

  /// Each object's content, or nil when it is missing.
  public func contents(of ids: [ObjectID]) async throws(GitError) -> [ObjectID: [UInt8]?] {
    try await catFile.contents(of: ids)
  }

  /// Each object's size, or nil when it is missing.
  public func sizes(of ids: [ObjectID]) async throws(GitError) -> [ObjectID: Int?] {
    try await catFile.sizes(of: ids)
  }

  public func close() async {
    await catFile.close()
  }
}

extension Git {
  /// The tree of a commit, or the tree itself when given a tree, such as the empty tree.
  public func treeID(of treeish: ObjectID, in repository: Repository) async throws(GitError) -> ObjectID {
    let output = try await output(["rev-parse", "--verify", "--quiet", "\(treeish.rawValue)^{tree}"], in: repository)
    let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let id = ObjectID(validating: text) else {
      throw .unexpectedOutput(arguments: ["rev-parse", "\(treeish.short)^{tree}"])
    }
    return id
  }
}

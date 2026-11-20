import Dependencies
import Foundation
import Git
import IssueReporting

/// A review's base after its branch moved onto newer upstream commits (issue #60).
public struct MovedBase: Sendable, Hashable {
  /// The commit the review compares against now: the new fork point, or the old base replayed onto it.
  public var commit: ObjectID
  public var move: UpstreamMove
  /// Whether ``commit`` was written into the review's object folder, rather than being in the repository.
  public var inReviewFolder: Bool
  /// Paths both the agent's commits before the review and the upstream changed, which keep the old base's
  /// version, so they still show the upstream's changes.
  public var conflicts: [String]

  public init(commit: ObjectID, move: UpstreamMove, inReviewFolder: Bool, conflicts: [String] = []) {
    self.commit = commit
    self.move = move
    self.inReviewFolder = inReviewFolder
    self.conflicts = conflicts
  }
}

/// Finds where a review's base should move after the agent rebased onto, or merged, newer upstream commits.
public struct BaseMoveClient: Sendable {
  /// The new base for `base`, or nil when the branch has not moved upstream. A replayed base is written into
  /// `reviewFolder`, never into the repository. `reviewedHeads` are HEADs the review saw, such as each round's,
  /// whose commits are the agent's and never upstream.
  public var movedBase:
    @Sendable (
      _ base: ObjectID, _ repository: Repository, _ reviewFolder: URL, _ format: ObjectFormat,
      _ reviewedHeads: [ObjectID]
    ) async throws -> MovedBase?

  public init(
    movedBase: @escaping @Sendable (
      _ base: ObjectID, _ repository: Repository, _ reviewFolder: URL, _ format: ObjectFormat,
      _ reviewedHeads: [ObjectID]
    ) async throws -> MovedBase?
  ) {
    self.movedBase = movedBase
  }
}

extension BaseMoveClient: DependencyKey {
  public static var liveValue: BaseMoveClient {
    BaseMoveClient { base, repository, folder, format, reviewedHeads in
      @Dependency(\.tools) var tools
      let git = try await Git(tools: tools.environment())
      return try await movedBase(
        base, in: repository, git: git, folder: folder, format: format, reviewedHeads: reviewedHeads)
    }
  }

  public static var testValue: BaseMoveClient {
    BaseMoveClient { _, _, _, _, _ in nil }
  }

  /// The new base: the new fork point when the review started on the upstream, and otherwise the old base's
  /// tree replayed onto the new fork point, as a commit in the review's folder.
  public static func movedBase(
    _ base: ObjectID, in repository: Repository, git: Git, folder: URL, format: ObjectFormat = .sha1,
    reviewedHeads: [ObjectID] = []
  ) async throws -> MovedBase? {
    guard let move = try await git.upstreamMove(of: base, in: repository, reviewedHeads: reviewedHeads) else {
      return nil
    }
    guard move.oldFork != base else { return MovedBase(commit: move.newFork, move: move, inReviewFolder: false) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var reading = repository
    if !reading.objectDirectories.contains(folder.path) { reading.objectDirectories.insert(folder.path, at: 0) }
    let replay = try await TreeReplay.replay(
      base, from: move.oldFork, onto: move.newFork, git: git, repository: reading, folder: folder, format: format)
    let commit = try TreeReplay.commit(
      tree: replay.tree, parent: move.newFork,
      message: "Diffraction review base \(base.short), replayed onto \(move.upstream) at \(move.newFork.short)",
      format: format, folder: folder)
    return MovedBase(commit: commit, move: move, inReviewFolder: true, conflicts: replay.conflicts)
  }
}

extension DependencyValues {
  public var baseMove: BaseMoveClient {
    get { self[BaseMoveClient.self] }
    set { self[BaseMoveClient.self] = newValue }
  }
}

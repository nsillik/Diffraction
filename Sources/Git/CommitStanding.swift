import Foundation

/// Where a commit the changes are counted from stands on the branch now (issue #74).
public enum CommitStanding: Sendable, Hashable {
  /// In the history of the comparison's new side.
  case onBranch
  /// Rewritten as another commit on the branch, as by a rebase or an amend.
  case rewritten(as: CommitSummary)
  case notOnBranch
}

extension ResolvedComparison {
  /// The commit the new side is, or is built on: HEAD for the working tree and the index.
  var headRevision: String {
    switch head {
    case let .commit(id): id.rawValue
    case .workingTree, .index: "HEAD"
    }
  }
}

extension Git {
  /// At most this many commits are offered to count changes from.
  public static let maximumRecentCommits = 50

  /// The commits reachable from a comparison's new side but not from its base, newest first. Empty before the
  /// first commit. Writes nothing.
  public func recentCommits(
    in comparison: ResolvedComparison, repository: Repository, limit: Int = Git.maximumRecentCommits
  ) async throws(GitError) -> [CommitSummary] {
    guard let head = try await verifiedCommit(comparison.headRevision, in: repository) else { return [] }
    var range = [head.rawValue]
    switch comparison.base {
    case let .commit(id), let .mergeBase(id, _, _): range.append("^\(id.rawValue)")
    case .emptyTree: break
    }
    return Git.commitSummaries(
      try await output(
        ["-c", "log.showSignature=false", "log", "--topo-order", "--no-color", "-z", "--max-count=\(limit)", Git.commitFormat]
          + range + ["--"], in: repository))
  }

  /// The commit a revision names.
  public func commitSummary(of revision: String, in repository: Repository) async throws(GitError) -> CommitSummary {
    let id = try await commit(revision, in: repository)
    let arguments = ["-c", "log.showSignature=false", "log", "--no-color", "-z", "--max-count=1", Git.commitFormat, id.rawValue, "--"]
    guard let summary = Git.commitSummaries(try await output(arguments, in: repository)).first else {
      throw .unexpectedOutput(arguments: arguments)
    }
    return summary
  }

  /// Where a commit stands: on the branch, rewritten as another commit there, or not on it.
  ///
  /// A rebase, an amend, and a squash all keep the author, the author date, and usually the subject. The rewritten
  /// commit may change more than this one did, so it only says where the commit went. The changes since are
  /// always counted from the commit itself.
  public func standing(of commit: CommitSummary, in comparison: ResolvedComparison, repository: Repository)
    async throws(GitError) -> CommitStanding
  {
    guard let head = try await verifiedCommit(comparison.headRevision, in: repository) else { return .notOnBranch }
    if try await isAncestor(commit.id, of: head, in: repository) { return .onBranch }
    let rewritten = try await recentCommits(in: comparison, repository: repository, limit: Git.maximumListedCommits)
      .first { $0.author == commit.author && $0.date == commit.date && $0.subject == commit.subject }
    return rewritten.map { .rewritten(as: $0) } ?? .notOnBranch
  }

  /// The upstream commits the review's base has and `commit` does not, as after a rebase or a merge: from where
  /// `commit` left the upstream branch to where the base's history does. Nil when there are none, or when `commit`
  /// is itself older than them.
  ///
  /// Only commits on an upstream branch count, as in ``upstreamMove(of:in:reviewedHeads:)``, and none of them may be
  /// the agent's own, by the reflogs. The base is often the agent's commit, and leaving it out would hide its work.
  /// The HEAD each round was sent at says nothing here: after a rebase, its history has the upstream's commits too.
  public func upstreamMissing(from commit: ObjectID, in comparison: ResolvedComparison, repository: Repository)
    async throws(GitError) -> (from: ObjectID, to: ObjectID)?
  {
    // A base replayed after a rebase is not in the branch's history, but the upstream commit under it is.
    guard let head = try await verifiedCommit(comparison.headRevision, in: repository),
      let base = try await mergeBase(comparison.base.id, head, in: repository)
    else { return nil }
    let ownBranch: String? =
      if case let .branch(name, _) = repository.head { "refs/heads/\(name)" } else { nil }
    var seen: Set<ObjectID> = []
    for candidate in Self.upstreamCandidates where candidate != ownBranch {
      guard let tip = try await verifiedCommit(candidate, in: repository), seen.insert(tip).inserted,
        let to = try await mergeBase(base, tip, in: repository),
        let from = try await mergeBase(commit, to, in: repository), from != to, from != commit
      else { continue }
      let missing = Set(try await revisions(from: [to], excluding: from, in: repository))
      let own = try await ownCommits(in: repository, reviewedHeads: [], excluding: from)
      return missing.isDisjoint(with: own) ? (from, to) : nil
    }
    return nil
  }
}

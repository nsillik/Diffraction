import Foundation

/// How a review's base fell behind its branch's upstream, as after the agent rebased onto `main` or merged it
/// (issue #60).
///
/// `oldFork` is where the review's base left the upstream, and `newFork` where HEAD leaves it now. The upstream
/// brought in what lies between them, which is not the agent's work.
public struct UpstreamMove: Sendable, Hashable {
  /// The branch the base came from, such as `main` or `origin/main`.
  public var upstream: String
  public var oldFork: ObjectID
  public var newFork: ObjectID

  public init(upstream: String, oldFork: ObjectID, newFork: ObjectID) {
    self.upstream = upstream
    self.oldFork = oldFork
    self.newFork = newFork
  }
}

/// One path's entry after a change between two trees, or nil when the change removed it.
public struct TreeChange: Sendable, Hashable {
  public var path: String
  public var mode: FileMode?
  public var id: ObjectID?

  public init(path: String, mode: FileMode?, id: ObjectID?) {
    self.path = path
    self.mode = mode
    self.id = id
  }
}

extension Git {
  /// The branches a review's base is looked for on, most likely first: the remote's default branch, then the
  /// usual names. The branch HEAD is on is never its own upstream.
  static let upstreamCandidates = [
    "refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main",
    "refs/heads/master",
  ]

  /// Whether HEAD has moved onto newer upstream commits than `base` left from, by a rebase or a merge. Nil when
  /// it has not, or when no upstream branch is found.
  ///
  /// For each candidate upstream, the fork point of `base` and the fork point of HEAD are found. When HEAD's
  /// strictly descends from the base's, the upstream moved under the branch. A squash or reword of the agent's
  /// own commits leaves the fork point where it was, so it is no move.
  ///
  /// The commits between the two fork points must all be other people's. The agent's own commits can reach the
  /// upstream too, when it pushes to it or its branch is merged there, and they are what the review is for. So
  /// when any of them was made on the branch, by its reflog, or is in the history of `reviewedHeads`, such as the
  /// HEAD each round was sent at, the base stays.
  public func upstreamMove(
    of base: ObjectID, in repository: Repository, reviewedHeads: [ObjectID] = []
  ) async throws(GitError) -> UpstreamMove? {
    guard let head = try await verifiedCommit("HEAD", in: repository) else { return nil }
    let ownBranch: String? =
      if case let .branch(name, _) = repository.head { "refs/heads/\(name)" } else { nil }
    var seen: Set<ObjectID> = []
    for candidate in Self.upstreamCandidates where candidate != ownBranch {
      guard let tip = try await verifiedCommit(candidate, in: repository), seen.insert(tip).inserted else { continue }
      guard let oldFork = try await mergeBase(base, tip, in: repository),
        let newFork = try await mergeBase(head, tip, in: repository), oldFork != newFork,
        try await isAncestor(oldFork, of: newFork, in: repository)
      else { continue }
      let brought = Set(try await revisions(from: [newFork], excluding: oldFork, in: repository))
      let own = try await ownCommits(in: repository, reviewedHeads: reviewedHeads, excluding: oldFork)
      // The upstream holds the agent's own work, so moving would hide it.
      guard brought.isDisjoint(with: own) else { return nil }
      return UpstreamMove(upstream: try await displayName(candidate, in: repository), oldFork: oldFork, newFork: newFork)
    }
    return nil
  }

  /// The paths that differ between two tree-ishes.
  public func changedPaths(from base: ObjectID, to head: ObjectID, in repository: Repository) async throws(GitError)
    -> [String]
  {
    let output = try await output(
      ["diff-tree", "-r", "--name-only", "-z", "--no-renames", base.rawValue, head.rawValue], in: repository)
    return Git.nullSeparated(output).filter { !$0.isEmpty }
  }

  /// Each path that differs between two tree-ishes, with its entry on the second, read-only. Renames are a
  /// removal and an addition.
  public func treeChanges(from base: ObjectID, to head: ObjectID, in repository: Repository) async throws(GitError)
    -> [TreeChange]
  {
    let arguments = ["diff-tree", "-r", "-z", "--no-renames", base.rawValue, head.rawValue]
    let fields = Git.nullSeparated(try await output(arguments, in: repository))
    var changes: [TreeChange] = []
    var index = 0
    // ":<old mode> <new mode> <old id> <new id> <status>", then the path.
    while index + 1 < fields.count {
      let header = fields[index].split(separator: " ")
      let path = fields[index + 1]
      index += 2
      guard header.count == 5, header[0].hasPrefix(":"), let mode = FileMode(octal: header[1]) else {
        throw .unexpectedOutput(arguments: arguments)
      }
      let deleted = header[4] == "D"
      changes.append(
        TreeChange(path: path, mode: deleted ? nil : mode, id: deleted ? nil : ObjectID(validating: String(header[3]))))
    }
    return changes
  }

  // MARK: Helpers

  /// Commits the agent made on the branch HEAD is on, by the branch's reflog, or HEAD's when it is detached; the
  /// commits a rebase rewrote, by HEAD's reflog; and the commits in the history of `reviewedHeads`, leaving out
  /// what `fork` already has.
  ///
  /// A reflog entry that made a commit here says so: `commit`, `commit (amend)`, `commit (merge)`,
  /// `cherry-pick`, or `revert`. Commits received by a fetch, pull, merge, or the end of a rebase are someone
  /// else's, and a branch's reflog never has the upstream commits made on another branch here.
  private func ownCommits(
    in repository: Repository, reviewedHeads: [ObjectID], excluding fork: ObjectID
  ) async throws(GitError) -> Set<ObjectID> {
    let ref: String =
      if case let .branch(name, _) = repository.head { "refs/heads/\(name)" } else { "HEAD" }
    var own: Set<ObjectID> = []
    for (log, made) in [(ref, Self.madeHere), ("HEAD", Self.rewrittenHere)] {
      let result = try await reading(repository).run(
        ["log", "-g", "--no-abbrev", "--format=%H%x1f%gs", log, "--"], in: repository.topLevel)
      guard result.status == 0 else { continue }
      for line in Git.lines(result.standardOutput) {
        let parts = line.split(separator: "\u{1f}", maxSplits: 1).map(String.init)
        guard parts.count == 2, let id = ObjectID(validating: parts[0]), made(parts[1]) else { continue }
        own.insert(id)
      }
    }
    let heads = reviewedHeads.filter { $0 != fork }
    if !heads.isEmpty {
      own.formUnion(try await revisions(from: heads, excluding: fork, in: repository))
    }
    return own
  }

  /// A branch reflog entry that made a commit on the branch.
  static func madeHere(_ subject: String) -> Bool {
    subject.hasPrefix("commit") || subject.hasPrefix("cherry-pick") || subject.hasPrefix("revert")
  }

  /// A HEAD reflog entry that rewrote one of the branch's commits during a rebase, such as `rebase (pick)` or
  /// `rebase -i (squash)`. The branch's own reflog has only the rebase's end, so the commits it rewrote are
  /// found here. The commits a rebase moves onto are never picked.
  static func rewrittenHere(_ subject: String) -> Bool {
    guard subject.hasPrefix("rebase") else { return false }
    return ["(pick)", "(reword)", "(edit)", "(squash)", "(fixup)"].contains { subject.contains($0) }
  }

  /// The commits reachable from `tips` but not from `excluded`. A tip that is not a commit here is skipped.
  private func revisions(from tips: [ObjectID], excluding excluded: ObjectID, in repository: Repository)
    async throws(GitError) -> [ObjectID]
  {
    var known: [ObjectID] = []
    for tip in tips where try await verifiedCommit(tip.rawValue, in: repository) != nil { known.append(tip) }
    guard !known.isEmpty else { return [] }
    let output = try await output(["rev-list"] + known.map(\.rawValue) + ["^\(excluded.rawValue)", "--"], in: repository)
    return Git.lines(output).compactMap { ObjectID(validating: $0) }
  }

  private func verifiedCommit(_ revision: String, in repository: Repository) async throws(GitError) -> ObjectID? {
    let result = try await reading(repository).run(
      ["rev-parse", "--verify", "-q", "--end-of-options", "\(revision)^{commit}"], in: repository.topLevel)
    return result.status == 0 ? Git.objectID(result.standardOutput) : nil
  }

  private func mergeBase(_ a: ObjectID, _ b: ObjectID, in repository: Repository) async throws(GitError) -> ObjectID? {
    let result = try await reading(repository).run(["merge-base", a.rawValue, b.rawValue], in: repository.topLevel)
    return result.status == 0 ? Git.objectID(result.standardOutput) : nil
  }

  private func isAncestor(_ a: ObjectID, of b: ObjectID, in repository: Repository) async throws(GitError) -> Bool {
    let result = try await reading(repository).run(
      ["merge-base", "--is-ancestor", a.rawValue, b.rawValue], in: repository.topLevel)
    return result.status == 0
  }

  /// A branch's short name, following `origin/HEAD` to the branch it names.
  private func displayName(_ ref: String, in repository: Repository) async throws(GitError) -> String {
    var name = ref
    if ref.hasSuffix("/HEAD") {
      let target = try await run(["symbolic-ref", "-q", ref], in: repository.topLevel)
      let text = String(decoding: target.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      if target.status == 0, !text.isEmpty { name = text }
    }
    for prefix in ["refs/heads/", "refs/remotes/"] where name.hasPrefix(prefix) { return String(name.dropFirst(prefix.count)) }
    return name
  }
}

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
  public func upstreamMove(of base: ObjectID, in repository: Repository) async throws(GitError) -> UpstreamMove? {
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

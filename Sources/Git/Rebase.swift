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

/// A tree with one side's changes replayed onto another base.
public struct Replay: Sendable, Hashable {
  public var tree: ObjectID
  /// Paths both sides changed, which keep the replayed tree's version.
  public var conflicts: [String]

  public init(tree: ObjectID, conflicts: [String]) {
    self.tree = tree
    self.conflicts = conflicts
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

  /// Replays the changes from `base` to `tree` onto `onto`, as a three-way merge of trees, so the result is
  /// `onto` with those changes. Paths both sides changed keep `tree`'s version and are listed.
  ///
  /// git writes the merged trees into `folder`, reading the repository's objects as alternates, and
  /// `alsoReading` before them, so nothing is written into the repository (issue #60).
  public func replay(
    _ tree: ObjectID, from base: ObjectID, onto: ObjectID, in repository: Repository, writingInto folder: URL,
    alsoReading: [URL] = []
  ) async throws(GitError) -> Replay {
    let writer = writing(into: folder, alsoReading: alsoReading, in: repository)
    let arguments = [
      "merge-tree", "--write-tree", "--name-only", "--no-messages", "--merge-base=\(base.rawValue)^{tree}",
      "\(tree.rawValue)^{tree}", "\(onto.rawValue)^{tree}",
    ]
    let result = try await writer.run(arguments, in: repository.topLevel)
    // 1 means the merge has conflicts, and still prints its tree.
    guard result.status == 0 || result.status == 1 else {
      throw .commandFailed(arguments: arguments, status: result.status, message: result.standardErrorText)
    }
    let lines = Git.lines(result.standardOutput)
    guard let first = lines.first, let merged = ObjectID(validating: first) else {
      throw .unexpectedOutput(arguments: arguments)
    }
    var conflicts: [String] = []
    for path in lines.dropFirst() where !path.isEmpty && !conflicts.contains(path) { conflicts.append(path) }
    guard !conflicts.isEmpty else { return Replay(tree: merged, conflicts: []) }
    return Replay(
      tree: try await taking(conflicts, from: tree, into: merged, writer: writer, in: repository), conflicts: conflicts)
  }

  /// A commit of `tree` on `parent`, written into `folder`, so a replayed base can be pinned like any commit.
  /// Its author and date are fixed, so the same tree on the same parent is always the same commit.
  public func commit(
    tree: ObjectID, parent: ObjectID, message: String, in repository: Repository, writingInto folder: URL
  ) async throws(GitError) -> ObjectID {
    var writer = writing(into: folder, alsoReading: [], in: repository)
    for (key, value) in [
      "GIT_AUTHOR_NAME": "Diffraction", "GIT_AUTHOR_EMAIL": "diffraction@localhost",
      "GIT_COMMITTER_NAME": "Diffraction", "GIT_COMMITTER_EMAIL": "diffraction@localhost",
      "GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000",
    ] {
      writer.additionalEnvironment[key] = value
    }
    let arguments = ["commit-tree", tree.rawValue, "-p", parent.rawValue, "-m", message]
    let output = try await writer.output(arguments, in: repository.topLevel)
    guard let id = Git.objectID(output) else { throw .unexpectedOutput(arguments: arguments) }
    return id
  }

  /// The paths that differ between two tree-ishes.
  public func changedPaths(from base: ObjectID, to head: ObjectID, in repository: Repository) async throws(GitError)
    -> [String]
  {
    let output = try await output(
      ["diff-tree", "-r", "--name-only", "-z", "--no-renames", base.rawValue, head.rawValue], in: repository)
    return Git.nullSeparated(output).filter { !$0.isEmpty }
  }

  // MARK: Helpers

  /// A git that writes objects into `folder` and reads `alsoReading`, then the repository's own objects.
  private func writing(into folder: URL, alsoReading: [URL], in repository: Repository) -> Git {
    var folders = [folder.path] + alsoReading.map(\.path)
    for path in repository.objectDirectories where !folders.contains(path) { folders.append(path) }
    return reading(repository, from: folders)
  }

  /// `merged` with each of `paths` as it is in `source`, or removed where `source` lacks it, through an index of
  /// its own in the temporary folder.
  private func taking(
    _ paths: [String], from source: ObjectID, into merged: ObjectID, writer: Git, in repository: Repository
  ) async throws(GitError) -> ObjectID {
    let index = FileManager.default.temporaryDirectory.appendingPathComponent("diffraction-replay-\(UUID().uuidString).index")
    defer { try? FileManager.default.removeItem(at: index) }
    var git = writer
    git.additionalEnvironment["GIT_INDEX_FILE"] = index.path
    _ = try await git.output(["read-tree", merged.rawValue], in: repository.topLevel)
    for path in paths {
      let entry = try await git.output(["ls-tree", "-z", "\(source.rawValue)^{tree}", "--", path], in: repository.topLevel)
      // "<mode> <type> <id>\t<path>"
      let fields = String(decoding: entry, as: UTF8.self).split(separator: "\t", maxSplits: 1).first?
        .split(separator: " ") ?? []
      if fields.count == 3 {
        _ = try await git.output(
          ["update-index", "--add", "--cacheinfo", "\(fields[0]),\(fields[2]),\(path)"], in: repository.topLevel)
      } else {
        _ = try await git.output(["update-index", "--force-remove", "--", path], in: repository.topLevel)
      }
    }
    let output = try await git.output(["write-tree"], in: repository.topLevel)
    guard let tree = Git.objectID(output) else { throw .unexpectedOutput(arguments: ["write-tree"]) }
    return tree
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

import Dependencies
import Foundation
import Git
import IssueReporting

/// What the changes since are counted from: a round's snapshot, or a commit (issue #74).
public enum ChangesSincePoint: Sendable, Hashable, Identifiable {
  /// The round must have a snapshot.
  case round(Round)
  case commit(CommitSummary)

  public enum ID: Sendable, Hashable {
    case round(RoundID)
    case commit(ObjectID)
  }

  /// Which point it is, whatever else about the round has changed, such as its delivery.
  public var id: ID {
    switch self {
    case let .round(round): .round(round.id)
    case let .commit(commit): .commit(commit.id)
    }
  }

  public var round: Round? {
    if case let .round(round) = self { round } else { nil }
  }

  public var commit: CommitSummary? {
    if case let .commit(commit) = self { commit } else { nil }
  }
}

/// What "changes since my review" compares: a round's snapshot or a commit, and the diff on screen now.
public struct ChangesSinceRequest: Sendable {
  public var point: ChangesSincePoint
  /// The diff on screen now, with its new sides, to snapshot the same way a send does.
  public var current: SnapshotRequest
  /// The changes-since document shown before, so the new one continues its row ids.
  public var previous: DiffDocument?
  /// The base the round's snapshot was built on, and the review's base now. When they differ, the upstream
  /// changes between them are left out, unless `showsUpstream` (issue #60). A commit's are found from git.
  public var roundBase: ObjectID?
  public var currentBase: ObjectID?
  public var showsUpstream: Bool

  public init(
    round: Round, current: SnapshotRequest, previous: DiffDocument? = nil, roundBase: ObjectID? = nil,
    currentBase: ObjectID? = nil, showsUpstream: Bool = false
  ) {
    self.init(
      point: .round(round), current: current, previous: previous, roundBase: roundBase, currentBase: currentBase,
      showsUpstream: showsUpstream)
  }

  public init(
    point: ChangesSincePoint, current: SnapshotRequest, previous: DiffDocument? = nil, roundBase: ObjectID? = nil,
    currentBase: ObjectID? = nil, showsUpstream: Bool = false
  ) {
    self.point = point
    self.current = current
    self.previous = previous
    self.roundBase = roundBase
    self.currentBase = currentBase
    self.showsUpstream = showsUpstream
  }

  /// Whether the review's base moved since the round, so there are upstream changes to leave out or show.
  public var baseMoved: Bool {
    guard let roundBase, let currentBase else { return false }
    return roundBase != currentBase
  }
}

/// The upstream changes between a round's base and the review's base now (issue #60).
public struct UpstreamChanges: Sendable, Hashable {
  public var from: ObjectID
  public var to: ObjectID
  /// The paths the upstream changed.
  public var paths: [String]
  /// Whether they are left out of the diff, rather than shown.
  public var leftOut: Bool
  /// Paths the agent and the upstream both changed, which show the upstream's changes too.
  public var conflicts: [String]
  /// Why they could not be left out, if they could not.
  public var problem: String?

  public init(
    from: ObjectID, to: ObjectID, paths: [String], leftOut: Bool, conflicts: [String] = [], problem: String? = nil
  ) {
    self.from = from
    self.to = to
    self.paths = paths
    self.leftOut = leftOut
    self.conflicts = conflicts
    self.problem = problem
  }
}

/// The diff from a round's snapshot to the code now (see docs/agentic-features.md, "Changes since my review").
public struct ChangesSince: Sendable {
  public var document: DiffDocument
  /// The repository, reading the review's object folder first, for loading the document's content.
  public var repository: Repository
  /// Paths whose content either side could not keep, such as a binary that changed between display and Send.
  /// They are not compared.
  public var notCompared: [String]
  /// The snapshot of the code now.
  public var currentTree: ObjectID
  /// The scratch folder that holds the snapshot of the code now. Keep it for as long as the document is shown;
  /// it is deleted when released.
  public var scratch: ScratchObjects?
  /// The upstream changes since the round's base, when the review's base moved (issue #60).
  public var upstream: UpstreamChanges?
  /// Where the commit compared from stands on the branch, when the point is a commit (issue #74).
  public var standing: CommitStanding?

  public init(
    document: DiffDocument, repository: Repository, notCompared: [String], currentTree: ObjectID,
    scratch: ScratchObjects? = nil, upstream: UpstreamChanges? = nil, standing: CommitStanding? = nil
  ) {
    self.upstream = upstream
    self.standing = standing
    self.document = document
    self.repository = repository
    self.notCompared = notCompared
    self.currentTree = currentTree
    self.scratch = scratch
  }
}

/// A temporary object folder for the snapshot of the code now, deleted when released.
///
/// A comparison runs after every refresh while "changes since" is open, so its snapshots are kept out of the
/// review's folder, where nothing would ever remove them. Git reads this folder first, then the review's,
/// then the repository's objects.
///
/// Each lives in a folder for its process, `Diffraction-changes-since/<pid>/<uuid>`. A folder is deleted when
/// its object is, but `deinit` does not run at quit, so the app removes its process's folder when it quits
/// and the folders of processes that are gone when it launches (issue #27).
public final class ScratchObjects: Sendable {
  public let directory: URL

  /// The folder every process's scratch folders are under.
  public static var root: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("Diffraction-changes-since", isDirectory: true)
  }

  public init(root: URL = ScratchObjects.root) throws {
    let folder = root.appendingPathComponent(String(getpid()), isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    directory = folder.appendingPathComponent("objects", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  deinit {
    try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
  }

  /// Removes this process's scratch folders, as the app quits.
  public static func removeThisProcessFolder(root: URL = ScratchObjects.root) {
    try? FileManager.default.removeItem(at: root.appendingPathComponent(String(getpid()), isDirectory: true))
  }

  /// Removes the folders of processes that are no longer running, as after a crash. A folder named by a UUID,
  /// as before folders were kept by process, is removed once it is a day old, because a copy of the app from
  /// before may still be running and reading it.
  public static func removeAbandonedFolders(root: URL = ScratchObjects.root, now: Date = Date()) {
    let manager = FileManager.default
    guard
      let names = try? manager.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
    else { return }
    for folder in names {
      let name = folder.lastPathComponent
      if let pid = pid_t(name) {
        guard pid != getpid(), !isRunning(pid) else { continue }
      } else {
        let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let modified, now.timeIntervalSince(modified) > 24 * 60 * 60 else { continue }
      }
      try? manager.removeItem(at: folder)
    }
  }

  private static func isRunning(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
  }
}

public enum ChangesSinceError: Error, Equatable, Sendable, LocalizedError {
  /// The round has no snapshot, because it was sent before snapshots, or its snapshot failed.
  case noSnapshot(round: Int)
  /// The review has gone, as after undoing the checkpoint that started it.
  case noReview

  public var errorDescription: String? {
    switch self {
    case let .noSnapshot(round): "Round \(round) did not record the diff you sent, so there is nothing to compare."
    case .noReview: "This review has not started, so there is nothing to compare."
    }
  }
}

/// Builds "changes since my review", through Dependencies so tests can replace it.
public struct ChangesSinceClient: Sendable {
  public var load: @Sendable (_ request: ChangesSinceRequest) async throws -> ChangesSince

  public init(load: @escaping @Sendable (_ request: ChangesSinceRequest) async throws -> ChangesSince) {
    self.load = load
  }
}

extension ChangesSinceClient: DependencyKey {
  public static var liveValue: ChangesSinceClient {
    let cache = ContentCache()
    return ChangesSinceClient { request in
      @Dependency(\.tools) var tools
      let git = try await Git(tools: tools.environment())
      return try await ChangesSince.load(request, git: git, cache: cache)
    }
  }

  public static var testValue: ChangesSinceClient {
    ChangesSinceClient { request in
      reportIssue("ChangesSinceClient.load is not set in this test.")
      throw ChangesSinceError.noSnapshot(round: request.point.round?.number ?? 0)
    }
  }
}

extension DependencyValues {
  public var changesSince: ChangesSinceClient {
    get { self[ChangesSinceClient.self] }
    set { self[ChangesSinceClient.self] = newValue }
  }
}

extension ChangesSince {
  /// Snapshots the diff on screen as a send would, then diffs the round's or commit's tree against it with git.
  ///
  /// Both trees live in the review's object folder, with what they share with the base borrowed from the
  /// repository, so git reads the folder first and the repository's objects as alternates. Nothing is written
  /// into the repository.
  public static func load(_ request: ChangesSinceRequest, git: Git, cache: ContentCache) async throws -> ChangesSince {
    var request = request
    let pointTree: ObjectID
    var contentNotKept: [String] = []
    var standing: CommitStanding?
    switch request.point {
    case let .round(round):
      guard let tree = round.snapshotTree.flatMap({ ObjectID(validating: $0) }) else {
        throw ChangesSinceError.noSnapshot(round: round.number)
      }
      pointTree = tree
      contentNotKept = round.contentNotKept
    case let .commit(commit):
      // git has the commit, so there is no snapshot. One without the upstream commits the branch has since moved
      // onto is replayed onto them, as a round's snapshot is. A rewritten commit is compared from as it was when
      // the reader chose it, so what the rewrite changed shows.
      let source = request.current.repository
      let comparison = request.current.document.comparison
      standing = try await git.standing(of: commit, in: comparison, repository: source)
      pointTree = try await git.treeID(of: commit.id, in: source)
      let missing = try await git.upstreamMissing(from: commit.id, in: comparison, repository: source)
      request.roundBase = missing?.from
      request.currentBase = missing?.to
    }
    let reviewFolder = request.current.objectDirectory
    // The snapshot of the code now, and anything derived from it, go in a scratch folder, never the review's.
    let scratch = try ScratchObjects()
    var now = request.current
    now.objectDirectory = scratch.directory
    now.keepsLFSContent = false
    let current = try await RoundSnapshot.capture(now, git: git)
    try Task.checkCancellation()
    var repository = request.current.repository
    repository.objectDirectories = [scratch.directory.path, reviewFolder.path]
    repository.pinnedBase = nil

    // A path either side could not keep has no content to compare. The round's tree takes the current entry
    // there, so git never reads the missing object, and the paths are listed instead. A collapsed folder is
    // in neither tree, so it is only listed.
    let notCompared = Set(contentNotKept + current.contentNotKept).sorted()
    let files = notCompared.filter { !$0.hasSuffix("/") }
    var from = pointTree
    // After a rebase onto newer upstream commits, the round's snapshot is replayed onto the review's base now,
    // so the diff holds the agent's changes and not the upstream's (issue #60).
    var upstream: UpstreamChanges?
    if request.baseMoved, let roundBase = request.roundBase, let currentBase = request.currentBase {
      let paths = (try? await git.changedPaths(from: roundBase, to: currentBase, in: repository)) ?? []
      if request.showsUpstream {
        upstream = UpstreamChanges(from: roundBase, to: currentBase, paths: paths, leftOut: false)
      } else {
        do {
          let replay = try await TreeReplay.replay(
            pointTree, from: roundBase, onto: currentBase, git: git, repository: repository, folder: scratch.directory,
            format: request.current.format)
          from = replay.tree
          upstream = UpstreamChanges(
            from: roundBase, to: currentBase, paths: paths, leftOut: true, conflicts: replay.conflicts)
        } catch {
          upstream = UpstreamChanges(
            from: roundBase, to: currentBase, paths: paths, leftOut: false, problem: error.localizedDescription)
        }
      }
      try Task.checkCancellation()
    }
    if !files.isEmpty {
      let reader = try ObjectReader(git: git, repository: repository, objectDirectories: [scratch.directory, reviewFolder])
      do {
        var changes: [SnapshotChange] = []
        for path in files {
          if let entry = try await Self.entry(at: path, in: current.tree, reader: reader, format: request.current.format) {
            changes.append(.file(path: path, mode: entry.mode, id: entry.id, content: .existing))
          } else {
            changes.append(.remove(path: path))
          }
        }
        let writer = SnapshotWriter(
          objects: ObjectStore(root: scratch.directory), directory: scratch.directory, format: request.current.format
        ) { ids in try await reader.contents(of: ids) }
        from = try await writer.write(base: from, changes: changes).tree
        await reader.close()
      } catch {
        await reader.close()
        throw error
      }
    }

    try Task.checkCancellation()
    let resolved = ResolvedComparison(
      comparison: .revision("\(pointTree.rawValue)..\(current.tree.rawValue)"), base: .commit(from),
      head: .commit(current.tree))
    let document = try await git.loadDocument(
      resolved: resolved, in: repository, following: request.previous, cache: cache)
    return ChangesSince(
      document: document, repository: repository, notCompared: notCompared, currentTree: current.tree, scratch: scratch,
      upstream: upstream, standing: standing)
  }

  /// The entry at a path in a tree, or nil if the path is not there.
  static func entry(at path: String, in tree: ObjectID, reader: ObjectReader, format: ObjectFormat) async throws
    -> TreeEntry?
  {
    var current = tree
    let components = path.split(separator: "/").map { Array($0.utf8) }
    for (index, name) in components.enumerated() {
      guard let bytes = try await reader.contents(of: [current])[current] ?? nil else { return nil }
      guard let entry = try GitTree.parse(bytes, format: format).first(where: { $0.name == name }) else { return nil }
      if index == components.count - 1 { return entry }
      guard entry.isTree else { return nil }
      current = entry.id
    }
    return nil
  }
}

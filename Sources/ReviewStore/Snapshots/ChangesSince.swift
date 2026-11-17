import Dependencies
import Foundation
import Git
import IssueReporting

/// What "changes since my review" compares: a sent round's snapshot, and the diff on screen now.
public struct ChangesSinceRequest: Sendable {
  /// The round to compare from. It must have a snapshot.
  public var round: Round
  /// The diff on screen now, with its new sides, to snapshot the same way a send does.
  public var current: SnapshotRequest
  /// The changes-since document shown before, so the new one continues its row ids.
  public var previous: DiffDocument?

  public init(round: Round, current: SnapshotRequest, previous: DiffDocument? = nil) {
    self.round = round
    self.current = current
    self.previous = previous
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

  public init(document: DiffDocument, repository: Repository, notCompared: [String], currentTree: ObjectID) {
    self.document = document
    self.repository = repository
    self.notCompared = notCompared
    self.currentTree = currentTree
  }
}

public enum ChangesSinceError: Error, Equatable, Sendable, LocalizedError {
  /// The round has no snapshot, because it was sent before snapshots, or its snapshot failed.
  case noSnapshot(round: Int)

  public var errorDescription: String? {
    switch self {
    case let .noSnapshot(round): "Round \(round) did not record the diff you sent, so there is nothing to compare."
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
      throw ChangesSinceError.noSnapshot(round: request.round.number)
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
  /// Snapshots the diff on screen as a send would, then diffs the round's tree against it with git.
  ///
  /// Both trees live in the review's object folder, with what they share with the base borrowed from the
  /// repository, so git reads the folder first and the repository's objects as alternates. Nothing is written
  /// into the repository.
  public static func load(_ request: ChangesSinceRequest, git: Git, cache: ContentCache) async throws -> ChangesSince {
    guard let roundTree = request.round.snapshotTree.flatMap({ ObjectID(validating: $0) }) else {
      throw ChangesSinceError.noSnapshot(round: request.round.number)
    }
    let folder = request.current.objectDirectory
    let current = try await RoundSnapshot.capture(request.current, git: git)
    var repository = request.current.repository
    repository.objectDirectory = folder.path
    repository.pinnedBase = nil

    // A path either side could not keep has no content to compare. The round's tree takes the current entry
    // there, so git never reads the missing object, and the paths are listed instead.
    let notCompared = Set(request.round.contentNotKept + current.contentNotKept).filter { !$0.hasSuffix("/") }.sorted()
    var from = roundTree
    if !notCompared.isEmpty {
      let reader = try ObjectReader(git: git, repository: repository, objectDirectory: folder)
      do {
        var changes: [SnapshotChange] = []
        for path in notCompared {
          if let entry = try await Self.entry(at: path, in: current.tree, reader: reader, format: request.current.format) {
            changes.append(.file(path: path, mode: entry.mode, id: entry.id, content: .existing))
          } else {
            changes.append(.remove(path: path))
          }
        }
        let writer = SnapshotWriter(
          objects: ObjectStore(root: folder), directory: folder, format: request.current.format
        ) { ids in try await reader.contents(of: ids) }
        from = try await writer.write(base: roundTree, changes: changes).tree
        await reader.close()
      } catch {
        await reader.close()
        throw error
      }
    }

    let resolved = ResolvedComparison(
      comparison: .revision("\(roundTree.rawValue)..\(current.tree.rawValue)"), base: .commit(from),
      head: .commit(current.tree))
    let document = try await git.loadDocument(
      resolved: resolved, in: repository, following: request.previous, cache: cache)
    return ChangesSince(document: document, repository: repository, notCompared: notCompared, currentTree: current.tree)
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

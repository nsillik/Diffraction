import Foundation
import Git

/// A tree with one side's changes replayed onto another base (issue #60).
public struct Replay: Sendable, Hashable {
  public var tree: ObjectID
  /// Paths both sides changed differently and that could not be merged. They keep the replayed side's version.
  public var conflicts: [String]

  public init(tree: ObjectID, conflicts: [String]) {
    self.tree = tree
    self.conflicts = conflicts
  }
}

/// Replays trees and writes commits into a folder of objects, never the repository.
///
/// git's own `merge-tree` and `commit-tree` would write into the folder, but writing an object the repository
/// already has makes git touch the repository's copy, to keep it from being pruned. So git here only reads,
/// with `diff-tree`, `cat-file`, and `merge-file -p` on temporary files, and the objects are written by
/// ``ObjectStore``, as snapshots are.
enum TreeReplay {
  /// `onto` with the changes from `base` to `tree`. A path only `tree` changed takes its entry; a path both
  /// changed is merged line by line, and keeps `tree`'s entry if the merge conflicts or cannot be made.
  ///
  /// `repository` must read every folder that holds the three trees. The new objects go into `folder`.
  static func replay(
    _ tree: ObjectID, from base: ObjectID, onto: ObjectID, git: Git, repository: Repository, folder: URL,
    format: ObjectFormat
  ) async throws -> Replay {
    let theirs = Dictionary(
      try await git.treeChanges(from: base, to: onto, in: repository).map { ($0.path, $0) },
      uniquingKeysWith: { first, _ in first })
    let ours = try await git.treeChanges(from: base, to: tree, in: repository)
    let reader = try ObjectReader(
      git: git, repository: repository, objectDirectories: repository.objectDirectories.map { URL(fileURLWithPath: $0) })
    do {
      var changes: [SnapshotChange] = []
      var conflicts: [String] = []
      for change in ours {
        try Task.checkCancellation()
        guard let other = theirs[change.path] else {
          changes.append(Self.change(change))
          continue
        }
        // Both made the same change: `onto` has it already.
        if other == change { continue }
        if let merged = try await Self.merge(change, other, base: base, git: git, repository: repository, reader: reader),
          let mode = change.mode
        {
          let id = ObjectStore.blobID(merged, format: format)
          changes.append(.file(path: change.path, mode: mode, id: id, content: .bytes(merged)))
        } else {
          conflicts.append(change.path)
          changes.append(Self.change(change))
        }
      }
      let ontoTree = try await git.treeID(of: onto, in: repository)
      let writer = SnapshotWriter(objects: ObjectStore(root: folder), directory: folder, format: format) { ids in
        try await reader.contents(of: ids)
      }
      let result = try await writer.write(base: ontoTree, changes: changes)
      await reader.close()
      return Replay(tree: result.tree, conflicts: conflicts)
    } catch {
      await reader.close()
      throw error
    }
  }

  /// A commit of `tree` on `parent` in `folder`, with a fixed author and date, so the same tree on the same
  /// parent is always the same commit.
  static func commit(tree: ObjectID, parent: ObjectID, message: String, format: ObjectFormat, folder: URL) throws -> ObjectID {
    let signature = "Diffraction <diffraction@localhost> 1700000000 +0000"
    let body = "tree \(tree.rawValue)\nparent \(parent.rawValue)\nauthor \(signature)\ncommitter \(signature)\n\n\(message)\n"
    return try ObjectStore(root: folder).writeObject(type: "commit", Array(body.utf8), format: format, into: folder)
  }

  /// The change as a snapshot change: the entry, already in a folder or the repository, or its removal.
  private static func change(_ change: TreeChange) -> SnapshotChange {
    guard let mode = change.mode, let id = change.id else { return .remove(path: change.path) }
    return .file(path: change.path, mode: mode, id: id, content: .existing)
  }

  /// Both sides' versions of one file merged against the base's, or nil when they conflict or cannot be merged
  /// as text, such as when one side removed it or it is not a regular file.
  private static func merge(
    _ ours: TreeChange, _ theirs: TreeChange, base: ObjectID, git: Git, repository: Repository, reader: ObjectReader
  ) async throws -> [UInt8]? {
    guard let ourID = ours.id, let theirID = theirs.id, let ourMode = ours.mode, let theirMode = theirs.mode,
      ourMode == theirMode, ourMode == .regular || ourMode == .executable
    else { return nil }
    // The file in the base, if it was there, read through the same folders.
    let baseOutput = try? await git.output(
      ["rev-parse", "--verify", "-q", "\(base.rawValue):\(ours.path)"], in: repository)
    let baseID = baseOutput.flatMap {
      ObjectID(validating: String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    let ids = [ourID, theirID] + (baseID.map { [$0] } ?? [])
    let contents = try await reader.contents(of: ids)
    guard let ourBytes = contents[ourID] ?? nil, let theirBytes = contents[theirID] ?? nil else { return nil }
    let baseBytes = baseID.flatMap { contents[$0] ?? nil } ?? []

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "diffraction-merge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let paths = ["ours", "base", "theirs"].map { folder.appendingPathComponent($0) }
    try Data(ourBytes).write(to: paths[0])
    try Data(baseBytes).write(to: paths[1])
    try Data(theirBytes).write(to: paths[2])
    // With -p, the merge goes to standard output and no file or object is written. Its status is the number of
    // conflicts, or negative when it cannot merge, such as for binary files.
    let result = try await git.run(["merge-file", "-p", "-q"] + paths.map(\.path), in: folder.path)
    return result.status == 0 ? Array(result.standardOutput) : nil
  }
}

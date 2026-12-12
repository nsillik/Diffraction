import Foundation
import Git

/// One change a round's snapshot makes to the base tree.
public enum SnapshotChange: Hashable, Sendable {
  /// Remove the base entry unless a file replaces it in the same snapshot.
  case remove(path: String)
  /// The path holds this file.
  case file(path: String, mode: FileMode, id: ObjectID, content: Content)
  /// The path was on screen without content the round can keep, such as a collapsed untracked directory.
  /// The base's entry, if any, stays.
  case excluded(path: String)

  public enum Content: Hashable, Sendable {
    /// The bytes on screen, written into the review's folder. They must hash to the entry's id.
    case bytes([UInt8])
    /// An object the review need not write now: one the base already has, one already in the review's
    /// folder, or a submodule's commit.
    case existing
    /// Content the round cannot keep, such as a binary file that changed between display and Send. The entry
    /// keeps the id that was shown, and the round lists the path.
    case notKept
  }

  public var path: String {
    switch self {
    case let .remove(path), let .file(path, _, _, _), let .excluded(path): path
    }
  }
}

/// A round's snapshot: its tree, and the paths whose content it could not keep.
public struct SnapshotResult: Hashable, Sendable {
  public var tree: ObjectID
  /// Paths whose content is not in the snapshot, in path order.
  public var contentNotKept: [String]
  /// Objects written into the review's folder, counting only new ones.
  public var objectsWritten: Int

  public init(tree: ObjectID, contentNotKept: [String] = [], objectsWritten: Int = 0) {
    self.tree = tree
    self.contentNotKept = contentNotKept
    self.objectsWritten = objectsWritten
  }
}

/// Writes a round's snapshot into the review's object folder: the base tree with the changes applied (see
/// docs/agentic-features.md, "Snapshots").
///
/// Everything is written in process, as loose objects, and only into the review's folder, so the repository's
/// objects are never touched. Only trees along changed paths are rebuilt. Unchanged subtrees keep the base's
/// ids, so the snapshot borrows them from the repository, as the review's diff already borrows its base.
public struct SnapshotWriter: Sendable {
  public var objects: ObjectStore
  public var directory: URL
  public var format: ObjectFormat
  /// Reads base trees, each by its id. A missing tree is an error.
  public var readTrees: @Sendable (_ ids: [ObjectID]) async throws -> [ObjectID: [UInt8]?]

  public init(
    objects: ObjectStore, directory: URL, format: ObjectFormat,
    readTrees: @escaping @Sendable (_ ids: [ObjectID]) async throws -> [ObjectID: [UInt8]?]
  ) {
    self.objects = objects
    self.directory = directory
    self.format = format
    self.readTrees = readTrees
  }

  public enum Failure: Error, Equatable, Sendable, LocalizedError {
    case missingTree(ObjectID)
    case malformedTree(ObjectID)
    case invalidPath(String)

    public var errorDescription: String? {
      switch self {
      case let .missingTree(id): "The base tree \(id.short) is not in the repository."
      case let .malformedTree(id): "The tree \(id.short) could not be read."
      case let .invalidPath(path): "The path \(path) cannot be stored in a tree."
      }
    }
  }

  /// Writes the snapshot of `base`, a tree, or the empty tree when nil, with `changes` applied.
  public func write(base: ObjectID?, changes: [SnapshotChange]) async throws -> SnapshotResult {
    var notKept: [String] = []
    var written = 0
    // The changes to each folder's direct entries, by folder path ("" for the root). Nil removes an entry.
    var leaves: [String: [[UInt8]: TreeEntry?]] = [:]
    var folders: Set<String> = [""]
    for change in changes {
      let components = change.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" })
      else {
        if case .excluded = change { notKept.append(change.path); continue }
        throw Failure.invalidPath(change.path)
      }
      let folder = components.dropLast().joined(separator: "/")
      for depth in 0..<components.count { folders.insert(components.prefix(depth).joined(separator: "/")) }
      let name = Array(components.last!.utf8)
      switch change {
      case .remove:
        // A rename can sort after the untracked file that replaced its source.
        if leaves[folder]?[name] == nil {
          leaves[folder, default: [:]][name] = .some(nil)
        }
      case .excluded:
        notKept.append(change.path)
      case let .file(_, mode, id, content):
        switch content {
        case let .bytes(bytes):
          let before = objects.contains(id, in: directory)
          let stored = try objects.writeBlob(bytes, format: format, into: directory)
          if stored != id { notKept.append(change.path) } else if !before { written += 1 }
        case .existing:
          break
        case .notKept:
          notKept.append(change.path)
        }
        leaves[folder, default: [:]][name] = TreeEntry(name: name, mode: mode, id: id)
      }
    }

    // Read the base's trees along the changed paths, one level at a time.
    var baseEntries: [String: [TreeEntry]] = [:]
    var level: [(folder: String, tree: ObjectID?)] = [("", base)]
    while !level.isEmpty {
      try Task.checkCancellation()
      let ids = level.compactMap(\.tree)
      let read = ids.isEmpty ? [:] : try await readTrees(ids)
      var next: [(String, ObjectID?)] = []
      for (folder, tree) in level {
        var entries: [TreeEntry] = []
        if let tree {
          guard let bytes = read[tree] ?? nil else { throw Failure.missingTree(tree) }
          do {
            entries = try GitTree.parse(bytes, format: format)
          } catch {
            throw Failure.malformedTree(tree)
          }
        }
        baseEntries[folder] = entries
        for child in folders where Self.parent(of: child) == folder && child != "" {
          let name = Array(Self.name(of: child).utf8)
          let entry = entries.first { $0.name == name && $0.isTree }
          next.append((child, entry?.id))
        }
      }
      level = next
    }

    // Rebuild from the deepest folder up.
    var rebuilt: [String: ObjectID?] = [:]
    for folder in folders.sorted(by: { Self.depth($0) > Self.depth($1) }) {
      try Task.checkCancellation()
      var entries: [[UInt8]: TreeEntry] = [:]
      for entry in baseEntries[folder] ?? [] { entries[entry.name] = entry }
      for (name, change) in leaves[folder] ?? [:] { entries[name] = change }
      for child in folders where child != "" && Self.parent(of: child) == folder {
        let name = Array(Self.name(of: child).utf8)
        guard let result = rebuilt[child] else { continue }
        if let tree = result {
          // A file set in this folder wins over a folder of the same name that only lost entries.
          if entries[name].map({ $0.isTree }) ?? true || leaves[folder]?[name] == nil {
            entries[name] = TreeEntry(name: name, mode: .directory, id: tree)
          }
        } else if entries[name]?.isTree == true {
          entries[name] = nil
        }
      }
      if entries.isEmpty && folder != "" {
        rebuilt[folder] = .some(nil)
        continue
      }
      let bytes = GitTree.serialize(Array(entries.values))
      let id = GitHash.objectID(type: "tree", bytes, like: ObjectStore.example(format))
      if !objects.contains(id, in: directory) {
        try objects.writeObject(type: "tree", bytes, format: format, into: directory)
        written += 1
      }
      rebuilt[folder] = id
    }
    guard let root = rebuilt[""] ?? nil else { throw Failure.missingTree(base ?? ObjectID("")) }
    return SnapshotResult(tree: root, contentNotKept: notKept.sorted(), objectsWritten: written)
  }

  static func parent(of folder: String) -> String {
    guard let slash = folder.lastIndex(of: "/") else { return "" }
    return String(folder[..<slash])
  }

  static func name(of folder: String) -> String {
    guard let slash = folder.lastIndex(of: "/") else { return folder }
    return String(folder[folder.index(after: slash)...])
  }

  static func depth(_ folder: String) -> Int {
    folder.isEmpty ? 0 : folder.count { $0 == "/" } + 1
  }
}

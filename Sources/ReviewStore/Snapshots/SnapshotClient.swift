import Darwin
import Dependencies
import Foundation
import Git
import IssueReporting

/// What a round's snapshot is made from: the diff on screen when the user sent it.
public struct SnapshotRequest: Sendable {
  /// The document on screen.
  public var document: DiffDocument
  public var repository: Repository
  /// The new side of each text file, by path, as the diff showed it. A missing one is recorded as not kept.
  public var texts: [String: FileContent]
  /// The review's object folder.
  public var objectDirectory: URL
  public var format: ObjectFormat

  public init(
    document: DiffDocument, repository: Repository, texts: [String: FileContent], objectDirectory: URL,
    format: ObjectFormat
  ) {
    self.document = document
    self.repository = repository
    self.texts = texts
    self.objectDirectory = objectDirectory
    self.format = format
  }
}

/// Records a round's snapshot, through Dependencies so tests can replace it.
public struct SnapshotClient: Sendable {
  public var capture: @Sendable (_ request: SnapshotRequest) async throws -> SnapshotResult

  public init(capture: @escaping @Sendable (_ request: SnapshotRequest) async throws -> SnapshotResult) {
    self.capture = capture
  }
}

extension SnapshotClient: DependencyKey {
  public static var liveValue: SnapshotClient {
    SnapshotClient { request in
      @Dependency(\.tools) var tools
      let git = try await Git(tools: tools.environment())
      return try await RoundSnapshot.capture(request, git: git)
    }
  }

  public static var testValue: SnapshotClient {
    SnapshotClient { _ in
      reportIssue("SnapshotClient.capture is not set in this test.")
      throw SnapshotWriter.Failure.invalidPath("(test)")
    }
  }
}

extension DependencyValues {
  public var snapshots: SnapshotClient {
    get { self[SnapshotClient.self] }
    set { self[SnapshotClient.self] = newValue }
  }
}

/// Builds a round's snapshot from the diff on screen, as recipe B of the snapshots spike does: the base tree,
/// with each file's new side as the diff showed it (see docs/agentic-features.md, "Snapshots").
///
/// Text comes from the diff, which rebuilt it from the base and the patch, so the round holds exactly what the
/// user read. Only binary and oversized files are read at Send: from disk for the working tree, otherwise
/// from the repository. Each is kept only if it still has the id the diff showed.
public enum RoundSnapshot {
  /// Files larger than this are not kept, and the round lists them.
  public static let maximumFileBytes = 100 * 1024 * 1024

  public static func capture(_ request: SnapshotRequest, git: Git) async throws -> SnapshotResult {
    // The base may be a replayed one in the review's folder (issue #60), so the folders the repository reads
    // are read here too.
    let reader = try ObjectReader(
      git: git, repository: request.repository,
      objectDirectories: request.repository.objectDirectories.map { URL(fileURLWithPath: $0) })
    do {
      let base: ObjectID? =
        switch request.document.comparison.base {
        case .emptyTree: nil
        case let .commit(id), let .mergeBase(id, _, _): try await git.treeID(of: id, in: request.repository)
        }
      let objects = ObjectStore(root: request.objectDirectory)
      // Each binary is written as soon as it is read, so a send holds one at a time, not all of them.
      var storedUnshown = 0
      let changes = await changes(for: request) { file, blob in
        guard let bytes = await readUnshown(file, blob: blob, request: request, reader: reader) else { return false }
        let existed = objects.contains(blob, in: request.objectDirectory)
        guard (try? objects.writeBlob(bytes, format: request.format, into: request.objectDirectory)) == blob else {
          return false
        }
        if !existed { storedUnshown += 1 }
        return true
      }
      // A comparison that is given up on stops here, before writing anything more.
      try Task.checkCancellation()
      let writer = SnapshotWriter(objects: objects, directory: request.objectDirectory, format: request.format) { ids in
        try await reader.contents(of: ids)
      }
      var result = try await writer.write(base: base, changes: changes)
      result.objectsWritten += storedUnshown
      await reader.close()
      return result
    } catch {
      await reader.close()
      throw error
    }
  }

  /// The snapshot's changes to the base, one or two per file in the document.
  ///
  /// `store` keeps a side the diff does not show as text, such as a binary file, in the review's folder, and
  /// returns false if its bytes no longer match `blob`.
  public static func changes(
    for request: SnapshotRequest, store: (DiffFile, ObjectID) async -> Bool
  ) async -> [SnapshotChange] {
    var changes: [SnapshotChange] = []
    for file in request.document.files {
      // The caller checks for cancellation once this returns.
      if Task.isCancelled { break }
      if case .renamed = file.status, let old = file.old { changes.append(.remove(path: old.path)) }
      if case .untrackedDirectory = file.content {
        changes.append(.excluded(path: file.path.hasSuffix("/") ? file.path : file.path + "/"))
        continue
      }
      guard let new = file.new else {
        if let old = file.old { changes.append(.remove(path: old.path)) }
        continue
      }
      guard let blob = new.blob else {
        // Nothing to name the entry by, so the base's entry stays, and the round says so.
        changes.append(.excluded(path: new.path))
        continue
      }
      let content: SnapshotChange.Content
      if new.mode.isSubmodule || blob == file.old?.blob {
        content = .existing
      } else if case .text = file.content {
        content = request.texts[new.path].map { .bytes($0.storedBytes) } ?? .notKept
      } else {
        content = await store(file, blob) ? .existing : .notKept
      }
      changes.append(.file(path: new.path, mode: new.mode, id: blob, content: content))
    }
    return changes
  }

  /// A binary or oversized new side: from disk for the working tree, if it still hashes to what was shown, or
  /// else from the repository.
  static func readUnshown(_ file: DiffFile, blob: ObjectID, request: SnapshotRequest, reader: ObjectReader) async
    -> [UInt8]?
  {
    switch request.document.comparison.head {
    case .workingTree:
      guard let new = file.new else { return nil }
      let path = (request.repository.topLevel as NSString).appendingPathComponent(new.path)
      guard let bytes = readFile(path, symlink: new.mode.isSymlink) else { return nil }
      return GitHash.blobID(bytes, like: blob) == blob ? bytes : nil
    case .index, .commit:
      guard let size = (try? await reader.sizes(of: [blob]))?[blob] ?? nil, size <= maximumFileBytes,
        let bytes = (try? await reader.contents(of: [blob]))?[blob] ?? nil
      else { return nil }
      return bytes
    }
  }

  /// A file's bytes, or a link's target, without following links, up to the size limit.
  static func readFile(_ path: String, symlink: Bool) -> [UInt8]? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_size <= maximumFileBytes else { return nil }
    if symlink {
      guard (info.st_mode & S_IFMT) == S_IFLNK else { return nil }
      var buffer = [UInt8](repeating: 0, count: Int(info.st_size) + 1)
      let count = readlink(path, &buffer, buffer.count)
      return count < 0 ? nil : Array(buffer[0..<count])
    }
    guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
    return FileManager.default.contents(atPath: path).map { Array($0) }
  }
}

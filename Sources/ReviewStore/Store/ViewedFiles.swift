import Dependencies
import Foundation
import Git
import SQLiteData

/// A file the reader marked viewed, with the version they saw (see docs/ux.md, "Live updates").
@Table("viewedFiles") public struct ViewedFile: Hashable, Sendable {
  public var commonDirectory: String
  public var worktree: String
  /// What the user asked to compare, as ``Comparison/storageKey`` spells it.
  public var comparison: String
  public var path: String
  /// The file's version when it was marked, as ``ViewedFile/version(of:)`` spells it.
  public var version: String
  public var viewedAt: Date
}

extension ViewedFile {
  /// What a file's mark depends on: both sides' blobs and modes, and for a file shown without its text,
  /// what the notice says. A mark shows only while the file is at the version it was marked at, so it
  /// resets when the file changes.
  public static func version(of file: DiffFile) -> String {
    func side(_ side: FileSide?) -> String {
      guard let side else { return "-" }
      return "\(side.blob?.rawValue ?? "?") \(side.mode)"
    }
    let content: String =
      switch file.content {
      // A generated file is text collapsed, so showing its diff keeps its mark.
      case .text, .generated: "text"
      case .binary: "binary"
      case let .tooLarge(byteCount): "large \(byteCount)"
      case let .untrackedDirectory(fileCount, byteCount): "folder \(fileCount) \(byteCount)"
      case .unmerged: "unmerged"
      case .submodule: "submodule"
      case .unavailable: "unavailable"
      // The blobs are the pointers, which name the content, so they already mark a new version.
      case .lfs: "lfs"
      }
    return "\(side(file.old))|\(side(file.new))|\(content)"
  }
}

extension ReviewStore {
  /// The versions of the files marked viewed in a comparison, by path.
  @concurrent public func viewedFiles(for key: ReviewKey) async throws -> [String: String] {
    try await read { db in
      try ViewedFile.where {
        $0.commonDirectory.eq(key.commonDirectory) && $0.worktree.eq(key.worktree)
          && $0.comparison.eq(key.comparison.storageKey)
      }
      .fetchAll(db)
      .reduce(into: [:]) { $0[$1.path] = $1.version }
    }
  }

  /// Marks a file viewed at a version, or clears its mark when `version` is nil.
  @concurrent public func setViewed(path: String, version: String?, for key: ReviewKey) async throws {
    @Dependency(\.date.now) var now
    try await write { db in
      try ViewedFile.where {
        $0.commonDirectory.eq(key.commonDirectory) && $0.worktree.eq(key.worktree)
          && $0.comparison.eq(key.comparison.storageKey) && $0.path.eq(path)
      }
      .delete()
      .execute(db)
      guard let version else { return }
      try ViewedFile.insert {
        ViewedFile(
          commonDirectory: key.commonDirectory, worktree: key.worktree, comparison: key.comparison.storageKey,
          path: path, version: version, viewedAt: now)
      }
      .execute(db)
    }
  }
}

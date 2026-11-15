import CryptoKit
import Darwin
import Foundation
import Testing

/// Every file and directory under a folder, with content hashes and metadata, to prove nothing changed.
///
/// Directory modification times catch files that were created and deleted again, such as lock files.
/// Access times are left out, because reading changes them.
struct RepositorySnapshot: Equatable, CustomStringConvertible {
  struct Entry: Equatable {
    var type: mode_t
    var permissions: mode_t
    var size: Int64
    var modified: timespec
    var changed: timespec
    var inode: ino_t
    var contentHash: String?

    static func == (lhs: Entry, rhs: Entry) -> Bool {
      lhs.type == rhs.type && lhs.permissions == rhs.permissions && lhs.size == rhs.size
        && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        && lhs.inode == rhs.inode && lhs.contentHash == rhs.contentHash
    }
  }

  var entries: [String: Entry]

  init(of root: String) throws {
    var entries: [String: Entry] = [:]
    func visit(_ relative: String) throws {
      let path = relative.isEmpty ? root : root + "/" + relative
      var info = stat()
      guard lstat(path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
      let type = info.st_mode & S_IFMT
      var hash: String?
      if type == S_IFREG {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
      } else if type == S_IFLNK {
        hash = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
      }
      entries[relative] = Entry(
        type: type, permissions: info.st_mode & 0o7777, size: info.st_size, modified: info.st_mtimespec,
        changed: info.st_ctimespec, inode: info.st_ino, contentHash: hash)
      if type == S_IFDIR {
        for name in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
          try visit(relative.isEmpty ? name : relative + "/" + name)
        }
      }
    }
    try visit("")
    self.entries = entries
  }

  /// The paths that differ, with what changed.
  func differences(from other: RepositorySnapshot) -> [String] {
    var result: [String] = []
    for path in Set(entries.keys).union(other.entries.keys).sorted() {
      switch (other.entries[path], entries[path]) {
      case (nil, _?): result.append("added \(path)")
      case (_?, nil): result.append("removed \(path)")
      case let (before?, after?) where before != after: result.append("changed \(path)")
      default: break
      }
    }
    return result
  }

  var description: String { "\(entries.count) entries" }
}

extension TestRepository {
  /// Snapshots of the working tree and every git directory the repository uses: in a linked worktree,
  /// `.git` is a file, and the real git directory and the common directory live elsewhere.
  func snapshots() async throws -> [String: RepositorySnapshot] {
    let directories = try await run("rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir")
      .split(separator: "\n").map(String.init)
    var result: [String: RepositorySnapshot] = [path: try RepositorySnapshot(of: path)]
    for directory in directories where !directory.hasPrefix(path + "/") {
      result[directory] = try RepositorySnapshot(of: directory)
    }
    return result
  }

  /// What changed between two sets of snapshots, as paths prefixed with their root.
  static func differences(_ before: [String: RepositorySnapshot], _ after: [String: RepositorySnapshot]) -> [String] {
    before.keys.sorted().flatMap { root in
      (after[root]?.differences(from: before[root]!) ?? ["missing \(root)"]).map { "\(root): \($0)" }
    }
  }

  /// Runs `body`, which may locate the repository itself, and records an issue if anything in the working
  /// tree or the git directories changed, in content or metadata. `allowing` names changes that are
  /// documented and accepted, such as a split index's shared file.
  func expectRepositoryUnchanged<T>(
    allowing allowed: (String) -> Bool = { _ in false },
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> T
  ) async throws -> T {
    let before = try await snapshots()
    let result = try await body()
    let after = try await snapshots()
    let changes = TestRepository.differences(before, after).filter { !allowed($0) }
    #expect(changes == [], "The operation changed the repository", sourceLocation: sourceLocation)
    return result
  }
}

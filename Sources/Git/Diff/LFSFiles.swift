import CryptoKit
import Foundation

/// A Git LFS pointer: the small text git stores in place of a file whose content lives in LFS (issue #71).
///
/// It names the content by its SHA-256 and size, as `version https://git-lfs.github.com/spec/v1`,
/// `oid sha256:<64 hex>`, and `size <bytes>`, each on its own line. Diffraction reads the content it names
/// without ever running git-lfs, which downloads and writes into the repository (see docs/tech-stack.md,
/// "Git LFS").
public struct LFSPointer: Hashable, Sendable {
  /// The content's SHA-256, as 64 lowercase hex digits.
  public let oid: String
  /// The content's size in bytes.
  public let size: Int

  public init?(oid: String, size: Int) {
    guard oid.utf8.count == 64, oid.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }),
      size >= 0
    else { return nil }
    self.oid = oid
    self.size = size
  }

  /// The first seven digits of the oid, as a short commit id is.
  public var shortOID: String { String(oid.prefix(7)) }

  /// The largest pointer git-lfs recognises. Anything larger is content, not a pointer.
  public static let maximumBytes = 1024
  static let version = "version https://git-lfs.github.com/spec/v1"

  /// The pointer in `bytes`, if they are one: the version line first, then `oid` and `size`, with any `ext-`
  /// lines git-lfs allows, under ``maximumBytes``.
  public static func parse(_ bytes: some BidirectionalCollection<UInt8>) -> LFSPointer? {
    guard bytes.count < maximumBytes, bytes.last == 0x0A else { return nil }
    let lines = String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    guard lines.first == Substring(version) else { return nil }
    var oid: String?
    var size: Int?
    for line in lines.dropFirst() {
      if line.hasPrefix("oid sha256:") {
        oid = String(line.dropFirst("oid sha256:".count))
      } else if line.hasPrefix("size "), let value = Int(line.dropFirst("size ".count)) {
        size = value
      } else if !line.hasPrefix("ext-") {
        return nil
      }
    }
    guard let oid, let size else { return nil }
    return LFSPointer(oid: oid, size: size)
  }

  /// The pointer as git-lfs writes it, which Diffraction's pointer filter also writes.
  public var bytes: [UInt8] {
    Array("\(Self.version)\noid sha256:\(oid)\nsize \(size)\n".utf8)
  }

  /// Both sides of a pointer file, rebuilt from its patch text: context and removed lines make the old side,
  /// context and added lines the new. A side counts only if its bytes hash to the blob git listed, so a patch
  /// whose context left part of the file out is never mistaken for one.
  static func sides(
    ofPatch hunkBytes: [UInt8], oldBlob: ObjectID?, newBlob: ObjectID?
  ) -> (old: LFSPointer?, new: LFSPointer?)? {
    guard hunkBytes.count < 4 * maximumBytes else { return nil }
    var old: [UInt8] = []
    var new: [UInt8] = []
    var start = hunkBytes.startIndex
    while start < hunkBytes.endIndex {
      let end = hunkBytes[start...].firstIndex(of: 0x0A).map { $0 + 1 } ?? hunkBytes.endIndex
      let line = hunkBytes[start..<end]
      start = end
      guard let marker = line.first else { continue }
      let text = line.dropFirst()
      switch marker {
      case UInt8(ascii: " "):
        old += text
        new += text
      case UInt8(ascii: "-"): old += text
      case UInt8(ascii: "+"): new += text
      default: continue  // `@@` headers, and `\ No newline at end of file`, which a pointer never has.
      }
    }
    func side(_ bytes: [UInt8], _ blob: ObjectID?) -> (matches: Bool, pointer: LFSPointer?) {
      guard let blob else { return (bytes.isEmpty, nil) }
      guard GitHash.blobID(bytes, like: blob) == blob, let pointer = parse(bytes) else { return (false, nil) }
      return (true, pointer)
    }
    let (oldMatches, oldPointer) = side(old, oldBlob)
    let (newMatches, newPointer) = side(new, newBlob)
    guard oldMatches, newMatches, oldPointer != nil || newPointer != nil else { return nil }
    return (oldPointer, newPointer)
  }
}

/// Where Git LFS content can be read without writing anything.
public enum LFSStore {
  /// The folder of LFS content kept beside a review's object folder, by oid, as the local store keeps it. A
  /// round copies its LFS images here, so they survive the working file changing and the store being pruned.
  public static func reviewDirectory(forObjectDirectory objects: String) -> String {
    ((objects as NSString).deletingLastPathComponent as NSString).appendingPathComponent("lfs/objects")
  }

  /// Where a store keeps an object: `<oid[0:2]>/<oid[2:4]>/<oid>`.
  public static func path(of pointer: LFSPointer, in directory: String) -> String {
    let oid = pointer.oid
    return "\(directory)/\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))/\(oid)"
  }

  /// Reads a file and returns it only if it is the pointer's content: its size, then its SHA-256. A file over
  /// `limit` is not read.
  static func verifiedContent(at path: String, of pointer: LFSPointer, limit: Int) throws -> Data? {
    var info = stat()
    guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) == pointer.size else {
      return nil
    }
    guard pointer.size <= limit else { throw ImageLoadError.tooLarge(byteCount: pointer.size) }
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let data = try handle.read(upToCount: pointer.size + 1) ?? (pointer.size == 0 ? Data() : nil),
      data.count == pointer.size
    else { return nil }
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return digest == pointer.oid ? data : nil
  }
}

extension Git {
  /// The local LFS store's object folder: `lfs.storage`'s, if set, which is relative to the common git
  /// directory, or `<common git directory>/lfs/objects`. A linked worktree shares its repository's.
  func lfsObjectDirectory(in repository: Repository) async -> String {
    var storage = repository.commonDirectory + "/lfs"
    if let output = try? await run(["config", "--get", "lfs.storage"], in: repository), output.status == 0 {
      let value = String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      if !value.isEmpty {
        storage = value.hasPrefix("/") ? value : (repository.commonDirectory as NSString).appendingPathComponent(value)
      }
    }
    return storage + "/objects"
  }

  /// The content an LFS pointer names, read without running git-lfs or writing anything, and checked against
  /// its size and SHA-256. At most `limit` bytes.
  ///
  /// The working tree's new side is the file on disk, which is the checked-out content, unless smudging was
  /// skipped and it is a pointer itself. Otherwise, in order: a review's copy (see
  /// ``LFSStore/reviewDirectory(forObjectDirectory:)``), the local LFS store, and lastly the working-tree file
  /// at the same path if it happens to be this content, as for the code now in the changes since a round.
  public func lfsContent(
    _ pointer: LFSPointer, path: String, isWorkingTreeSide: Bool, in repository: Repository,
    limit: Int = ImageLimits.fileBytes
  ) async throws -> Data {
    let workingFile = repository.topLevel + "/" + path
    if isWorkingTreeSide {
      if let data = try LFSStore.verifiedContent(at: workingFile, of: pointer, limit: limit) { return data }
      // A file on disk that is not this content, and not a pointer to it, changed since the diff was made.
      // Only a file small enough to be a pointer is read to check.
      var info = stat()
      if stat(workingFile, &info) == 0, info.st_size < LFSPointer.maximumBytes,
        let onDisk = FileManager.default.contents(atPath: workingFile), LFSPointer.parse(onDisk) == pointer
      {
        // Smudging was skipped, so the content can only be in a store.
      } else {
        throw GitError.contentChanged(path: path)
      }
    }
    var directories = repository.lfsObjectDirectories
    directories += repository.objectDirectories.map(LFSStore.reviewDirectory(forObjectDirectory:))
    directories.append(await lfsObjectDirectory(in: repository))
    for directory in directories {
      if let data = try LFSStore.verifiedContent(at: LFSStore.path(of: pointer, in: directory), of: pointer, limit: limit) {
        return data
      }
    }
    if !isWorkingTreeSide, let data = try LFSStore.verifiedContent(at: workingFile, of: pointer, limit: limit) {
      return data
    }
    throw LFSError.notDownloaded(path: path, pointer: pointer)
  }
}

public enum LFSError: Error, Equatable, Sendable, LocalizedError {
  /// The content is in Git LFS but not in the local store.
  case notDownloaded(path: String, pointer: LFSPointer)

  public var errorDescription: String? {
    switch self {
    case let .notDownloaded(path, pointer):
      let size = ByteCountFormatter.string(fromByteCount: Int64(pointer.size), countStyle: .file)
      let quoted = path.contains(where: { $0 == " " || $0 == "\"" || $0 == "'" }) ? "'\(path.replacingOccurrences(of: "'", with: "'\\''"))'" : path
      return
        "This version is in Git LFS but not downloaded (\(size), sha256 \(pointer.shortOID)). To download it, run git lfs pull --include=\(quoted), or git lfs fetch for a commit that is not checked out."
    }
  }
}

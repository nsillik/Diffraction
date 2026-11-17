import Foundation
import Git

/// One entry of a git tree object.
public struct TreeEntry: Hashable, Sendable {
  /// The entry's name: one path component, as bytes.
  public var name: [UInt8]
  public var mode: FileMode
  public var id: ObjectID

  public init(name: [UInt8], mode: FileMode, id: ObjectID) {
    self.name = name
    self.mode = mode
    self.id = id
  }

  public var isTree: Bool { mode == .directory }
}

/// Reads and writes git's tree format: for each entry, its octal mode, a space, its name, a NUL, and its
/// id as raw bytes, sorted as git sorts them.
public enum GitTree {
  public enum Failure: Error, Equatable, Sendable {
    case malformed
  }

  public static func parse(_ bytes: [UInt8], format: ObjectFormat) throws(Failure) -> [TreeEntry] {
    let idLength = format == .sha256 ? 32 : 20
    var entries: [TreeEntry] = []
    var index = 0
    while index < bytes.count {
      guard let space = bytes[index...].firstIndex(of: 0x20),
        let mode = FileMode(octal: String(decoding: bytes[index..<space], as: UTF8.self)),
        let nul = bytes[(space + 1)...].firstIndex(of: 0), nul > space + 1, nul + idLength < bytes.count
      else { throw .malformed }
      let name = Array(bytes[(space + 1)..<nul])
      let raw = bytes[(nul + 1)..<(nul + 1 + idLength)]
      entries.append(TreeEntry(name: name, mode: mode, id: ObjectID(raw.map { String(format: "%02x", $0) }.joined())))
      index = nul + 1 + idLength
    }
    return entries
  }

  /// The tree object's bytes, with entries in git's order.
  public static func serialize(_ entries: [TreeEntry]) -> [UInt8] {
    var bytes: [UInt8] = []
    for entry in sorted(entries) {
      bytes += Array(entry.mode.description.utf8)
      bytes.append(0x20)
      bytes += entry.name
      bytes.append(0)
      bytes += hexBytes(entry.id.rawValue)
    }
    return bytes
  }

  /// Git's order: by name bytes, where a tree's name compares as if it ended in `/`.
  public static func sorted(_ entries: [TreeEntry]) -> [TreeEntry] {
    entries.sorted { sortKey($0).lexicographicallyPrecedes(sortKey($1)) }
  }

  private static func sortKey(_ entry: TreeEntry) -> [UInt8] {
    entry.isTree ? entry.name + [0x2F] : entry.name
  }

  private static func hexBytes(_ hex: String) -> [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(hex.utf8.count / 2)
    var high: UInt8?
    for character in hex.utf8 {
      let value: UInt8 = character <= 0x39 ? character - 0x30 : (character | 0x20) - 0x61 + 10
      if let first = high {
        bytes.append(first << 4 | value)
        high = nil
      } else {
        high = value
      }
    }
    return bytes
  }
}

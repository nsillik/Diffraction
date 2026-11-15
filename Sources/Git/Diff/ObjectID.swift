import Foundation

/// A full git object id in hex: 40 characters for SHA-1 repositories, 64 for SHA-256.
///
/// Blob ids double as content identity. Equal blob ids mean equal bytes, so caches of file content and
/// highlights are keyed by them (see docs/diff-model.md, "Identity").
public struct ObjectID: Hashable, Sendable, Comparable, CustomStringConvertible {
  public var rawValue: String

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  /// An id only if the text is 40 or 64 lowercase hex digits, as git prints full SHA-1 and SHA-256 ids.
  public init?(validating text: some StringProtocol) {
    guard text.utf8.count == 40 || text.utf8.count == 64,
      text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
    else { return nil }
    self.rawValue = String(text)
  }

  /// Whether this is git's all-zero id, which means "no object" in diff output.
  public var isNull: Bool { rawValue.allSatisfy { $0 == "0" } }

  /// The first eight characters, for display.
  public var short: String { String(rawValue.prefix(8)) }

  public var description: String { rawValue }

  public static func < (lhs: ObjectID, rhs: ObjectID) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A git file mode, such as `100644`.
public struct FileMode: Hashable, Sendable, CustomStringConvertible {
  /// The mode as git prints it, in octal.
  public var rawValue: UInt32

  public init(rawValue: UInt32) {
    self.rawValue = rawValue
  }

  /// Parses git's octal form, such as `"100755"`.
  public init?(octal: some StringProtocol) {
    guard let value = UInt32(octal, radix: 8) else { return nil }
    self.rawValue = value
  }

  public static let regular = FileMode(rawValue: 0o100644)
  public static let executable = FileMode(rawValue: 0o100755)
  public static let symlink = FileMode(rawValue: 0o120000)
  /// A submodule's commit.
  public static let gitlink = FileMode(rawValue: 0o160000)
  public static let directory = FileMode(rawValue: 0o040000)

  public var isSymlink: Bool { self == .symlink }
  public var isSubmodule: Bool { self == .gitlink }
  public var isExecutable: Bool { self == .executable }

  public var description: String { String(rawValue, radix: 8) }
}

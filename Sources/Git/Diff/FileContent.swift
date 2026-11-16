import Foundation

/// The full text of one side of one file, held as UTF-8 and split into lines.
///
/// Content is loaded lazily through ``DiffClient/content`` and cached by its ``id``. It is immutable and
/// shares its storage when copied, so a worker can build it and hand it to the main actor for free.
///
/// Line numbers are 1-based, as git prints them. A trailing newline does not start an extra line.
public struct FileContent: Equatable, Sendable {
  /// The blob id of the content as git stores it, before any re-encoding.
  public let id: ObjectID
  /// The text as UTF-8, with any byte-order mark removed.
  public let bytes: [UInt8]
  /// The encoding the file was stored in.
  public let encoding: TextEncoding
  /// The byte offset of each line's start, then the end of the text. The count is `lineCount + 1`.
  @usableFromInline let lineStarts: [UInt32]

  /// Splits text that is already UTF-8.
  public init(id: ObjectID, utf8 bytes: [UInt8], encoding: TextEncoding = .utf8) {
    self.id = id
    self.bytes = bytes
    self.encoding = encoding
    self.lineStarts = FileContent.lineStarts(bytes)
  }

  /// Decodes stored bytes: UTF-8 with or without a byte-order mark, and Latin-1 for anything else.
  public init(id: ObjectID, decoding stored: [UInt8]) {
    if stored.starts(with: [0xEF, 0xBB, 0xBF]) {
      self.init(id: id, utf8: Array(stored.dropFirst(3)), encoding: .utf8WithByteOrderMark)
    } else if String(validating: stored, as: UTF8.self) != nil {
      self.init(id: id, utf8: stored, encoding: .utf8)
    } else {
      // Every byte sequence is valid Latin-1, so nothing is lost or replaced.
      var scalars = String.UnicodeScalarView()
      scalars.append(contentsOf: stored.map(Unicode.Scalar.init))
      self.init(id: id, utf8: Array(String(scalars).utf8), encoding: .latin1)
    }
  }

  public var lineCount: Int { lineStarts.count - 1 }

  /// Heap bytes held: the text and its line index. Caches count this against their bounds.
  public var memoryBytes: Int {
    bytes.capacity + lineStarts.capacity * MemoryLayout<UInt32>.stride + MemoryLayout<FileContent>.stride
  }

  /// Whether the last line ends with a newline. Empty content counts as ending with one.
  public var endsWithNewline: Bool { bytes.last.map { $0 == 0x0A } ?? true }

  /// A line's bytes without its line ending. CRLF and LF lines read the same, unless
  /// `keepingCarriageReturn` is true, which keeps a CR before the newline.
  @inlinable
  public func lineBytes(_ number: Int, keepingCarriageReturn: Bool = false) -> ArraySlice<UInt8> {
    precondition(number >= 1 && number <= lineCount, "Line \(number) is outside 1...\(lineCount)")
    let start = Int(lineStarts[number - 1])
    var end = Int(lineStarts[number])
    if end > start, bytes[end - 1] == 0x0A { end -= 1 }
    if !keepingCarriageReturn, end > start, bytes[end - 1] == 0x0D { end -= 1 }
    return bytes[start..<end]
  }

  /// A line's text without its line ending.
  public func line(_ number: Int) -> String {
    String(decoding: lineBytes(number), as: UTF8.self)
  }

  /// The whole text.
  public var text: String { String(decoding: bytes, as: UTF8.self) }

  /// The bytes as git stores them, which hash to ``id``: the byte-order mark restored, or Latin-1 encoded
  /// again. The review store writes these into its own object folder.
  public var storedBytes: [UInt8] {
    switch encoding {
    case .utf8: return bytes
    case .utf8WithByteOrderMark: return [0xEF, 0xBB, 0xBF] + bytes
    case .latin1:
      // Decoding mapped each stored byte to the scalar with the same value, so this is lossless.
      return String(decoding: bytes, as: UTF8.self).unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
    }
  }

  static func lineStarts(_ bytes: [UInt8]) -> [UInt32] {
    var starts: [UInt32] = [0]
    starts.reserveCapacity(bytes.count / 32 + 2)
    bytes.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return }
      var offset = 0
      while offset < buffer.count, let hit = memchr(base + offset, 0x0A, buffer.count - offset) {
        offset = UnsafeRawPointer(hit) - UnsafeRawPointer(base) + 1
        starts.append(UInt32(offset))
      }
    }
    // A last line without a newline still counts.
    if let last = starts.last, Int(last) < bytes.count { starts.append(UInt32(bytes.count)) }
    return starts
  }
}

/// The encoding a file was stored in. ``FileContent`` always holds UTF-8.
public enum TextEncoding: Hashable, Sendable {
  case utf8
  case utf8WithByteOrderMark
  /// Bytes that are not valid UTF-8, read one byte per character.
  case latin1
}

import Foundation

/// Adds entries to `permissions.allow` in a Claude Code settings file by inserting text, so every other byte
/// stays as the user wrote it: key order, layout, comments-free JSON numbers such as `0.1`, everything.
///
/// It finds the top-level object, its `permissions` object, and that object's `allow` array, by their byte
/// offsets, then inserts in the layout around them. The result is parsed again and checked before it is
/// used, so an insertion that went wrong is refused rather than written.
enum SettingsText {
  static func addingAllowEntries(_ entries: [String], to text: String, path: String) throws(SetupError) -> String {
    guard !entries.isEmpty else { return text }
    let bytes = Array(text.utf8)
    let encoded = entries.map(json)
    if bytes.allSatisfy(isSpace) {
      let list = encoded.map { "      " + $0 }.joined(separator: ",\n")
      return "{\n  \"permissions\": {\n    \"allow\": [\n\(list)\n    ]\n  }\n}\n"
    }

    var parser = Parser(bytes: bytes)
    do {
      try parser.parse()
    } catch {
      throw .unexpectedShape(path, "the JSON could not be read for editing")
    }
    let found = parser.found
    guard let topOpen = found.topOpen else { throw .notAnObject(path) }
    let unit = indentUnit(bytes, found: found)

    var insertion: (range: Range<Int>, text: String)
    if let open = found.allowOpen, let close = found.allowClose {
      if let last = found.allowLastEnd {
        if bytes[open..<close].contains(0x0A) {
          let indent = lineIndent(bytes, at: last - 1)
          insertion = (last..<last, encoded.map { ",\n" + indent + $0 }.joined())
        } else {
          insertion = (last..<last, encoded.map { ", " + $0 }.joined())
        }
      } else {
        let indent = lineIndent(bytes, at: open)
        let list = encoded.map { indent + unit + $0 }.joined(separator: ",\n")
        insertion = ((open + 1)..<close, "\n" + list + "\n" + indent)
      }
    } else if let open = found.permissionsOpen {
      let indent = lineIndent(bytes, at: open)
      let member = indent + unit
      let list = encoded.map { member + unit + $0 }.joined(separator: ",\n")
      let allow = "\n" + member + "\"allow\": [\n" + list + "\n" + member + "]"
      insertion = ((open + 1)..<(open + 1), allow + (found.permissionsEmpty ? "\n" + indent : ","))
    } else {
      let list = encoded.map { unit + unit + unit + $0 }.joined(separator: ",\n")
      let permissions =
        "\n" + unit + "\"permissions\": {\n" + unit + unit + "\"allow\": [\n" + list + "\n" + unit + unit + "]\n" + unit + "}"
      insertion = ((topOpen + 1)..<(topOpen + 1), permissions + (found.topEmpty ? "\n" : ","))
    }

    var result = bytes
    result.replaceSubrange(insertion.range, with: Array(insertion.text.utf8))
    let updated = String(decoding: result, as: UTF8.self)
    // The edit must leave valid JSON that allows every entry, or nothing is written.
    guard let object = try? JSONSerialization.jsonObject(with: Data(result)) as? [String: Any],
      let allow = (object["permissions"] as? [String: Any])?["allow"] as? [Any],
      Set(entries).isSubset(of: Set(allow.compactMap { $0 as? String }))
    else { throw .unexpectedShape(path, "the entries could not be added safely") }
    return updated
  }

  static func json(_ string: String) -> String {
    String(decoding: (try? JSONEncoder().encode(string)) ?? Data("\"\"".utf8), as: UTF8.self)
  }

  static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

  /// The whitespace that starts the line holding `index`.
  static func lineIndent(_ bytes: [UInt8], at index: Int) -> String {
    var start = index
    while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
    var end = start
    while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 { end += 1 }
    return String(decoding: bytes[start..<end], as: UTF8.self)
  }

  /// One level of the file's indentation, from its first top-level key, or two spaces.
  static func indentUnit(_ bytes: [UInt8], found: Parser.Found) -> String {
    guard let key = found.firstTopKey else { return "  " }
    let indent = lineIndent(bytes, at: key)
    return indent.isEmpty || lineIndent(bytes, at: found.topOpen ?? 0) == indent ? "  " : indent
  }

  /// Finds the containers the edit needs, by byte offset. JSON only, nested at most 256 deep.
  struct Parser {
    struct Found {
      var topOpen: Int?
      var topEmpty = true
      var firstTopKey: Int?
      var permissionsOpen: Int?
      var permissionsEmpty = true
      var allowOpen: Int?
      var allowClose: Int?
      /// Just after the last element of `allow`, or nil when it is empty.
      var allowLastEnd: Int?
    }

    struct Malformed: Error {}

    let bytes: [UInt8]
    var index = 0
    var found = Found()

    init(bytes: [UInt8]) {
      self.bytes = bytes
    }

    mutating func parse() throws(Malformed) {
      skipSpace()
      guard peek == UInt8(ascii: "{") else { throw Malformed() }
      try value(path: [], depth: 0)
      skipSpace()
      guard index == bytes.count else { throw Malformed() }
    }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func skipSpace() {
      while let byte = peek, SettingsText.isSpace(byte) { index += 1 }
    }

    mutating func value(path: [String], depth: Int) throws(Malformed) {
      guard depth < 256 else { throw Malformed() }
      skipSpace()
      switch peek {
      case UInt8(ascii: "{"): try object(path: path, depth: depth)
      case UInt8(ascii: "["): try array(path: path, depth: depth)
      case UInt8(ascii: "\""): _ = try string()
      case nil: throw Malformed()
      default:
        // A number, true, false, or null: up to the next delimiter.
        let start = index
        while let byte = peek, !SettingsText.isSpace(byte), byte != UInt8(ascii: ","), byte != UInt8(ascii: "}"),
          byte != UInt8(ascii: "]")
        {
          index += 1
        }
        guard index > start else { throw Malformed() }
      }
    }

    mutating func object(path: [String], depth: Int) throws(Malformed) {
      let open = index
      index += 1
      if path.isEmpty { found.topOpen = open }
      if path == ["permissions"] { found.permissionsOpen = open }
      skipSpace()
      if peek == UInt8(ascii: "}") {
        index += 1
        return
      }
      if path.isEmpty { found.topEmpty = false }
      if path == ["permissions"] { found.permissionsEmpty = false }
      while true {
        skipSpace()
        let keyStart = index
        if path.isEmpty, found.firstTopKey == nil { found.firstTopKey = keyStart }
        let key = try string()
        skipSpace()
        guard peek == UInt8(ascii: ":") else { throw Malformed() }
        index += 1
        // Only the paths the edit needs are named; deeper keys never match them.
        let child = path.count < 2 ? path + [key] : path + ["?"]
        try value(path: child, depth: depth + 1)
        skipSpace()
        if peek == UInt8(ascii: ",") {
          index += 1
          continue
        }
        guard peek == UInt8(ascii: "}") else { throw Malformed() }
        index += 1
        return
      }
    }

    mutating func array(path: [String], depth: Int) throws(Malformed) {
      let open = index
      index += 1
      let isAllow = path == ["permissions", "allow"]
      if isAllow { found.allowOpen = open }
      skipSpace()
      if peek == UInt8(ascii: "]") {
        if isAllow { found.allowClose = index }
        index += 1
        return
      }
      while true {
        try value(path: path + ["?"], depth: depth + 1)
        if isAllow { found.allowLastEnd = index }
        skipSpace()
        if peek == UInt8(ascii: ",") {
          index += 1
          continue
        }
        guard peek == UInt8(ascii: "]") else { throw Malformed() }
        if isAllow { found.allowClose = index }
        index += 1
        return
      }
    }

    /// A string, decoded, with the index past its closing quote.
    mutating func string() throws(Malformed) -> String {
      guard peek == UInt8(ascii: "\"") else { throw Malformed() }
      let start = index
      index += 1
      while let byte = peek, byte != UInt8(ascii: "\"") {
        index += byte == UInt8(ascii: "\\") ? 2 : 1
      }
      guard peek == UInt8(ascii: "\"") else { throw Malformed() }
      index += 1
      guard let decoded = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index])) else {
        throw Malformed()
      }
      return decoded
    }
  }
}

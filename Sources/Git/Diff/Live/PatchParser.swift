import Foundation

/// One file's section of a patch from `git diff-index -p` or `git diff-tree -p`, with the pinned flags.
struct FilePatch: Equatable, Sendable {
  var oldPath: String?
  var newPath: String?
  var kind = Kind.modified
  var similarity = 0
  var oldMode: FileMode?
  var newMode: FileMode?
  var oldBlob: ObjectID?
  var newBlob: ObjectID?
  var isBinary = false
  var hunks: [DiffDocumentBuilder.PatchHunk] = []
  /// The hunk text, from the first `@@` to the end of the section, for rebuilding the new side.
  var hunkBytes: [UInt8] = []
  /// A type change, such as a file becoming a symlink, which git prints as a deletion and an addition.
  var typeChanged = false
  /// For a type change, the added section's hunks, which rebuild the new side from nothing.
  var addedSectionHunkBytes: [UInt8]?

  enum Kind: Equatable, Sendable {
    case modified
    case added
    case deleted
    case renamed
    case copied
  }

  var path: String { newPath ?? oldPath ?? "" }
}

/// Parses patches at the byte level. Paths may be quoted and need not be UTF-8.
///
/// Only the headers become values. Hunk lines become kinds, and their text stays in ``FilePatch/hunkBytes``.
enum PatchParser {
  static func parse(_ data: Data) throws(GitError) -> [FilePatch] {
    try parse(Array(data))
  }

  static func parse(_ data: [UInt8]) throws(GitError) -> [FilePatch] {
    var files: [FilePatch] = []
    var current: FilePatch?
    var hunkStart: Int?
    var remainingOld = 0
    var remainingNew = 0

    func finish(at end: Int) {
      guard var file = current else { return }
      if let start = hunkStart { file.hunkBytes = Array(data[start..<end]) }
      files.append(file)
      current = nil
      hunkStart = nil
    }

    var lineStart = 0
    while lineStart < data.count {
      var lineEnd = lineStart
      while lineEnd < data.count, data[lineEnd] != 0x0A { lineEnd += 1 }
      let line = data[lineStart..<lineEnd]
      defer { lineStart = lineEnd + 1 }

      // Hunk bodies are the hot path.
      if remainingOld > 0 || remainingNew > 0 {
        let kind: DiffDocumentBuilder.PatchLine
        switch line.first {
        case UInt8(ascii: " "), nil: kind = .context
        case UInt8(ascii: "-"): kind = .removed
        case UInt8(ascii: "+"): kind = .added
        case UInt8(ascii: "\\"): continue
        default: throw .unexpectedOutput(arguments: ["diff"])
        }
        if kind != .added { remainingOld -= 1 }
        if kind != .removed { remainingNew -= 1 }
        guard remainingOld >= 0, remainingNew >= 0, current != nil else {
          throw .unexpectedOutput(arguments: ["diff"])
        }
        // In place: a copy here would make every line copy the hunk's whole array.
        current!.hunks[current!.hunks.count - 1].lines.append(kind)
        continue
      }
      // "\ No newline at end of file" after a hunk's last line.
      if line.first == UInt8(ascii: "\\") { continue }

      if line.starts(with: prefixDiff) {
        finish(at: lineStart)
        var file = FilePatch()
        if let (old, new) = headerPaths(line.dropFirst(prefixDiff.count)) {
          file.oldPath = old
          file.newPath = new
        }
        current = file
        continue
      }
      // git prints this line unquoted, so a crafted name could add header lines after it. The loader passes
      // `--diff-filter=u` so it never appears. If it does, everything up to the next file is ignored.
      if line.starts(with: prefixUnmerged) {
        finish(at: lineStart)
        continue
      }
      // Taken out of `current` while it changes, so its arrays are not shared and grow in place.
      guard var file = current else { continue }
      current = nil
      defer { current = file }

      if line.starts(with: prefixHunk) {
        if hunkStart == nil { hunkStart = lineStart }
        guard let hunk = parseHunkHeader(line) else { throw .unexpectedOutput(arguments: ["diff"]) }
        remainingOld = hunk.oldCount
        remainingNew = hunk.newCount
        file.hunks.append(hunk)
      } else if hunkStart != nil {
        throw .unexpectedOutput(arguments: ["diff"])
      } else if let value = value(line, after: "index ") {
        let fields = value.split(separator: UInt8(ascii: " "))
        let ids = fields.first?.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: true) ?? []
        guard ids.count == 2 else { throw .unexpectedOutput(arguments: ["diff"]) }
        guard let old = ObjectID(validating: String(decoding: ids[0], as: UTF8.self)),
          let new = ObjectID(validating: String(decoding: ids[1], as: UTF8.self))
        else { throw .unexpectedOutput(arguments: ["diff"]) }
        file.oldBlob = old.isNull ? nil : old
        file.newBlob = new.isNull ? nil : new
        if fields.count > 1, let mode = FileMode(octal: String(decoding: fields[1], as: UTF8.self)) {
          file.oldMode = file.oldMode ?? mode
          file.newMode = file.newMode ?? mode
        }
      } else if let value = value(line, after: "new file mode ") {
        file.kind = .added
        file.oldPath = nil
        file.newMode = mode(value)
      } else if let value = value(line, after: "deleted file mode ") {
        file.kind = .deleted
        file.newPath = nil
        file.oldMode = mode(value)
      } else if let value = value(line, after: "old mode ") {
        file.oldMode = mode(value)
      } else if let value = value(line, after: "new mode ") {
        file.newMode = mode(value)
      } else if let value = value(line, after: "rename from ") {
        file.kind = .renamed
        file.oldPath = path(value)
      } else if let value = value(line, after: "rename to ") {
        file.newPath = path(value)
      } else if let value = value(line, after: "copy from ") {
        file.kind = .copied
        file.oldPath = path(value)
      } else if let value = value(line, after: "copy to ") {
        file.newPath = path(value)
      } else if let value = value(line, after: "similarity index ") {
        file.similarity = Int(String(decoding: value.dropLast(), as: UTF8.self)) ?? 0
      } else if let value = value(line, after: "--- ") {
        if file.kind != .added, let path = prefixedPath(value, prefix: "a/") { file.oldPath = path }
      } else if let value = value(line, after: "+++ ") {
        if file.kind != .deleted, let path = prefixedPath(value, prefix: "b/") { file.newPath = path }
      } else if line.starts(with: Array("Binary files ".utf8)) || line.starts(with: Array("GIT binary patch".utf8)) {
        file.isBinary = true
      }
    }
    finish(at: data.count)
    if remainingOld > 0 || remainingNew > 0 { throw .unexpectedOutput(arguments: ["diff"]) }
    return files
  }

  /// Joins the deletion and addition git prints for a type change into one file.
  static func mergeTypeChanges(_ patches: [FilePatch]) -> [FilePatch] {
    var result: [FilePatch] = []
    result.reserveCapacity(patches.count)
    var index = 0
    while index < patches.count {
      let first = patches[index]
      guard index + 1 < patches.count, first.kind == .deleted, patches[index + 1].kind == .added,
        let path = first.oldPath, patches[index + 1].newPath == path
      else {
        result.append(first)
        index += 1
        continue
      }
      let second = patches[index + 1]
      var merged = first
      merged.kind = .modified
      merged.typeChanged = true
      merged.newPath = second.newPath
      merged.newMode = second.newMode
      merged.newBlob = second.newBlob
      merged.isBinary = first.isBinary || second.isBinary
      let removed = first.hunks.reduce(0) { $0 + $1.oldCount }
      let added = second.hunks.reduce(0) { $0 + $1.newCount }
      merged.hunks =
        removed + added == 0
        ? []
        : [
          DiffDocumentBuilder.PatchHunk(
            oldStart: removed == 0 ? 0 : 1, oldCount: removed, newStart: added == 0 ? 0 : 1, newCount: added,
            lines: Array(repeating: .removed, count: removed) + Array(repeating: .added, count: added))
        ]
      merged.hunkBytes = first.hunkBytes + second.hunkBytes
      merged.addedSectionHunkBytes = second.hunkBytes
      result.append(merged)
      index += 2
    }
    return result
  }

  private static let prefixDiff = Array("diff --git ".utf8)
  private static let prefixUnmerged = Array("* Unmerged path ".utf8)
  private static let prefixHunk = Array("@@ -".utf8)

  private static func value(_ line: ArraySlice<UInt8>, after prefix: String) -> ArraySlice<UInt8>? {
    let bytes = Array(prefix.utf8)
    return line.starts(with: bytes) ? line.dropFirst(bytes.count) : nil
  }

  private static func mode(_ value: ArraySlice<UInt8>) -> FileMode? {
    FileMode(octal: String(decoding: value, as: UTF8.self))
  }

  /// Parses `@@ -a,b +c,d @@ heading`. A missing count is 1.
  static func parseHunkHeader(_ line: ArraySlice<UInt8>) -> DiffDocumentBuilder.PatchHunk? {
    var index = line.startIndex + prefixHunk.count
    func number() -> Int? {
      var value = 0
      var digits = 0
      while index < line.endIndex, line[index] >= 0x30, line[index] <= 0x39, digits < 12 {
        value = value * 10 + Int(line[index] - 0x30)
        index += 1
        digits += 1
      }
      // More than 12 digits is not a real line count; rejecting it avoids overflow.
      let tooLong = index < line.endIndex && line[index] >= 0x30 && line[index] <= 0x39
      return digits > 0 && !tooLong ? value : nil
    }
    func range() -> (Int, Int)? {
      guard let start = number() else { return nil }
      guard index < line.endIndex, line[index] == UInt8(ascii: ",") else { return (start, 1) }
      index += 1
      guard let count = number() else { return nil }
      return (start, count)
    }
    guard let old = range(), line[index...].starts(with: Array(" +".utf8)) else { return nil }
    index += 2
    guard let new = range(), line[index...].starts(with: Array(" @@".utf8)) else { return nil }
    index += 3
    if index < line.endIndex, line[index] == UInt8(ascii: " ") { index += 1 }
    return DiffDocumentBuilder.PatchHunk(
      oldStart: old.0, oldCount: old.1, newStart: new.0, newCount: new.1,
      heading: String(decoding: line[index...], as: UTF8.self), lines: [])
  }

  /// A path after `--- ` or `+++ `, without its prefix. Nil for `/dev/null`.
  private static func prefixedPath(_ value: ArraySlice<UInt8>, prefix: String) -> String? {
    var raw = value
    // git appends a tab when the name contains a space, so the end of the name is unambiguous.
    if raw.last == UInt8(ascii: "\t") { raw = raw.dropLast() }
    let bytes = unquote(raw)
    guard bytes != Array("/dev/null".utf8) else { return nil }
    let prefixBytes = Array(prefix.utf8)
    return decode(bytes.starts(with: prefixBytes) ? Array(bytes.dropFirst(prefixBytes.count)) : bytes)
  }

  /// A path after `rename from` and the like, with no prefix.
  private static func path(_ value: ArraySlice<UInt8>) -> String {
    decode(unquote(value))
  }

  /// The two paths of `diff --git a/<old> b/<new>`. Used when no other header names the file, as for an
  /// empty added file or a mode change. Unquoted names are split in the middle, as git itself does.
  static func headerPaths(_ value: ArraySlice<UInt8>) -> (String, String)? {
    if value.first == UInt8(ascii: "\"") || value.last == UInt8(ascii: "\"") {
      guard let (first, rest) = quotedOrPlainToken(value), let (second, _) = quotedOrPlainToken(rest) else {
        return nil
      }
      guard first.starts(with: Array("a/".utf8)), second.starts(with: Array("b/".utf8)) else { return nil }
      return (decode(Array(first.dropFirst(2))), decode(Array(second.dropFirst(2))))
    }
    // "a/<name> b/<name>": both names are the same when no rename header follows.
    let length = value.count
    guard length >= 5, (length - 5) % 2 == 0 else { return nil }
    let nameLength = (length - 5) / 2
    let old = value.dropFirst(2).prefix(nameLength)
    let new = value.suffix(nameLength)
    guard value.starts(with: Array("a/".utf8)), Array(value.dropFirst(2 + nameLength).prefix(3)) == Array(" b/".utf8)
    else { return nil }
    return (decode(Array(old)), decode(Array(new)))
  }

  private static func quotedOrPlainToken(_ value: ArraySlice<UInt8>) -> ([UInt8], ArraySlice<UInt8>)? {
    if value.first == UInt8(ascii: "\"") {
      var index = value.startIndex + 1
      while index < value.endIndex, value[index] != UInt8(ascii: "\"") {
        index += value[index] == UInt8(ascii: "\\") ? 2 : 1
      }
      guard index < value.endIndex else { return nil }
      let token = unquote(value[value.startIndex...index])
      return (token, value[(index + 1)...].drop { $0 == UInt8(ascii: " ") })
    }
    guard let space = value.firstIndex(of: UInt8(ascii: " ")) else { return (Array(value), []) }
    return (Array(value[..<space]), value[(space + 1)...])
  }

  /// Undoes git's C-style quoting: `\"`, `\\`, `\t`, `\n`, and octal bytes such as `\303\251`.
  static func unquote(_ value: ArraySlice<UInt8>) -> [UInt8] {
    guard value.count >= 2, value.first == UInt8(ascii: "\""), value.last == UInt8(ascii: "\"") else {
      return Array(value)
    }
    let body = Array(value.dropFirst().dropLast())
    var output: [UInt8] = []
    output.reserveCapacity(body.count)
    var index = 0
    while index < body.count {
      guard body[index] == UInt8(ascii: "\\"), index + 1 < body.count else {
        output.append(body[index])
        index += 1
        continue
      }
      let next = body[index + 1]
      switch next {
      case UInt8(ascii: "n"): output.append(0x0A); index += 2
      case UInt8(ascii: "t"): output.append(0x09); index += 2
      case UInt8(ascii: "a"): output.append(0x07); index += 2
      case UInt8(ascii: "b"): output.append(0x08); index += 2
      case UInt8(ascii: "f"): output.append(0x0C); index += 2
      case UInt8(ascii: "r"): output.append(0x0D); index += 2
      case UInt8(ascii: "v"): output.append(0x0B); index += 2
      case UInt8(ascii: "0")...UInt8(ascii: "7"):
        var byte = 0
        var end = index + 1
        while end < body.count, end < index + 4, (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(body[end]) {
          byte = byte * 8 + Int(body[end] - UInt8(ascii: "0"))
          end += 1
        }
        output.append(UInt8(truncatingIfNeeded: byte))
        index = end
      default:
        output.append(next)
        index += 2
      }
    }
    return output
  }

  /// Paths are shown as UTF-8. Bytes that are not UTF-8 become replacement characters.
  static func decode(_ bytes: [UInt8]) -> String {
    String(decoding: bytes, as: UTF8.self)
  }
}

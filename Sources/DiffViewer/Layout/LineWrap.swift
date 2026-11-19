import Foundation

/// Where one line of text breaks when it is wrapped to a width (issue #44).
///
/// The diff's font is monospaced, so a line wraps by columns: every character is one column, a wide one,
/// such as CJK or most emoji, is two, and a tab runs to the next multiple of four from the start of its
/// visual line, as the drawing's tab stops do. Drawing, hit-testing, and the row heights all use the same
/// breaks, so they never disagree.
nonisolated struct WrappedLine: Hashable, Sendable {
  /// The UTF-16 offset where each visual line after the first starts.
  var breaks: [Int]
  /// How many columns continuation lines are indented, so they line up after the line's own indent.
  var indent: Int

  static let single = WrappedLine(breaks: [], indent: 0)

  /// How many visual lines the line takes.
  var lineCount: Int { breaks.count + 1 }

  /// The UTF-16 range of visual line `index` in a line `length` units long.
  func range(ofVisualLine index: Int, length: Int) -> Range<Int> {
    let start = index == 0 ? 0 : breaks[index - 1]
    let end = index < breaks.count ? breaks[index] : length
    return start..<max(start, end)
  }

  /// The visual line that holds a UTF-16 offset. An offset at a break belongs to the line it starts.
  func visualLine(containing offset: Int) -> Int {
    var low = 0
    var high = breaks.count
    while low < high {
      let middle = (low + high) / 2
      if breaks[middle] <= offset { low = middle + 1 } else { high = middle }
    }
    return low
  }
}

nonisolated enum LineWrapper {
  /// The fewest columns a line wraps to, so a very narrow pane clips text rather than wrapping it a
  /// character at a time.
  static let minimumColumns = 8
  static let tabWidth = 4

  /// Wraps one line, given as its UTF-8 bytes, to `columns` columns.
  static func wrap(_ bytes: ArraySlice<UInt8>, columns: Int) -> WrappedLine {
    let columns = max(columns, minimumColumns)
    // A line short enough can't wrap: no byte takes more columns than a tab's four.
    if bytes.count * tabWidth <= columns { return .single }
    return bytes.withUnsafeBufferPointer { buffer in
      if buffer.allSatisfy({ $0 < 0x80 }) {
        return wrap(ASCIIUnits(bytes: buffer), columns: columns)
      }
      return wrap(GraphemeUnits(String(decoding: buffer, as: UTF8.self)), columns: columns)
    }
  }

  /// Wraps a run of units: characters, each with its UTF-16 length and width.
  private static func wrap(_ units: some WrapUnits, columns: Int) -> WrappedLine {
    let count = units.count
    // Continuation lines line up after the line's leading whitespace, up to half the width.
    var indent = 0
    var index = 0
    while index < count, units.isSpace(index) {
      indent += units.width(index, column: indent)
      index += 1
    }
    indent = min(indent, columns / 2)

    var breaks: [Int] = []
    var start = 0
    var offset = 0
    while start < count {
      let available = breaks.isEmpty ? columns : columns - indent
      var column = 0
      let end: Int
      let endOffset: Int
      // The end of the last whitespace run, where a soft break can go.
      var softBreak: (index: Int, offset: Int)?
      var unitOffset = offset
      var position = start
      // Whitespace before any text, such as the indent, is no place to break.
      var hasText = false
      while position < count {
        let width = units.width(position, column: column)
        let isSpace = units.isSpace(position)
        // Whitespace may run past the edge, so a line never starts with the space that broke it.
        if column + width > available, position > start, !isSpace { break }
        column += width
        unitOffset += units.length(position)
        position += 1
        if isSpace, hasText { softBreak = (position, unitOffset) }
        if !isSpace { hasText = true }
      }
      if position >= count { break }
      // Break after the last whitespace, or in the middle of a word too long for a line of its own.
      if let softBreak, softBreak.index > start {
        end = softBreak.index
        endOffset = softBreak.offset
      } else {
        end = position
        endOffset = unitOffset
      }
      breaks.append(endOffset)
      start = end
      offset = endOffset
    }
    return WrappedLine(breaks: breaks, indent: breaks.isEmpty ? 0 : indent)
  }

  /// The columns a character takes: two for wide East Asian characters and most emoji, none for joiners and
  /// other invisible format characters, and one for everything else.
  static func columns(of scalar: Unicode.Scalar) -> Int {
    switch scalar.value {
    case 0x200B...0x200F, 0x2060...0x2064, 0xFEFF: 0
    case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
      0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F,
      0x1F900...0x1F9FF, 0x20000...0x3FFFD:
      2
    default: 1
    }
  }
}

/// The characters of one line, for ``LineWrapper``.
nonisolated private protocol WrapUnits {
  var count: Int { get }
  /// The UTF-16 length of character `index`.
  func length(_ index: Int) -> Int
  /// The columns character `index` takes when it starts at `column` of its visual line.
  func width(_ index: Int, column: Int) -> Int
  func isSpace(_ index: Int) -> Bool
}

/// ASCII: each byte is one character, one UTF-16 unit, and one column, except a tab.
nonisolated private struct ASCIIUnits: WrapUnits {
  let bytes: UnsafeBufferPointer<UInt8>
  var count: Int { bytes.count }
  func length(_ index: Int) -> Int { 1 }
  func width(_ index: Int, column: Int) -> Int {
    bytes[index] == 0x09 ? LineWrapper.tabWidth - column % LineWrapper.tabWidth : 1
  }
  func isSpace(_ index: Int) -> Bool { bytes[index] == 0x20 || bytes[index] == 0x09 }
}

/// Anything else: each grapheme cluster is one character, so a break never splits an emoji or an accent from
/// its letter.
nonisolated private struct GraphemeUnits: WrapUnits {
  private var lengths: [Int32] = []
  /// A character's columns, or -1 for a tab.
  private var widths: [Int8] = []
  private var spaces: [Bool] = []

  init(_ text: String) {
    for character in text {
      lengths.append(Int32(character.utf16.count))
      spaces.append(character == " " || character == "\t")
      if character == "\t" {
        widths.append(-1)
      } else {
        widths.append(Int8(character.unicodeScalars.first.map(LineWrapper.columns(of:)) ?? 1))
      }
    }
  }

  var count: Int { lengths.count }
  func length(_ index: Int) -> Int { Int(lengths[index]) }
  func width(_ index: Int, column: Int) -> Int {
    widths[index] < 0 ? LineWrapper.tabWidth - column % LineWrapper.tabWidth : Int(widths[index])
  }
  func isSpace(_ index: Int) -> Bool { spaces[index] }
}

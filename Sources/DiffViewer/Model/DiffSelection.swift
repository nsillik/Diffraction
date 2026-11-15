import Foundation
import Git

/// A place in one side's text: a row and a UTF-16 offset into its line.
nonisolated public struct TextPosition: Hashable, Sendable, Comparable {
  public var row: Int
  public var offset: Int

  public init(row: Int, offset: Int) {
    self.row = row
    self.offset = offset
  }

  public static func < (lhs: TextPosition, rhs: TextPosition) -> Bool {
    lhs.row != rhs.row ? lhs.row < rhs.row : lhs.offset < rhs.offset
  }
}

/// A selection on one side of the diff. It never spans both sides, because a comment anchors to one.
///
/// A line selection covers whole lines, and comes from `v` or Shift-arrow. A character selection comes
/// from the mouse. Both skip filler, headers, collapsed rows, and notices when copied.
nonisolated public struct DiffSelection: Hashable, Sendable {
  public var side: DiffSide
  public var anchor: TextPosition
  public var head: TextPosition
  public var granularity: Granularity

  public enum Granularity: Hashable, Sendable {
    case character
    case line
  }

  public init(side: DiffSide, anchor: TextPosition, head: TextPosition, granularity: Granularity) {
    self.side = side
    self.anchor = anchor
    self.head = head
    self.granularity = granularity
  }

  /// Whole lines from one row to another.
  public static func lines(side: DiffSide, from anchor: Int, to head: Int) -> DiffSelection {
    DiffSelection(
      side: side, anchor: TextPosition(row: anchor, offset: 0), head: TextPosition(row: head, offset: 0),
      granularity: .line)
  }

  public var lowerBound: TextPosition { min(anchor, head) }
  public var upperBound: TextPosition { max(anchor, head) }
  public var rows: ClosedRange<Int> { lowerBound.row...upperBound.row }

  /// A character selection whose ends meet selects nothing.
  public var isEmpty: Bool { granularity == .character && anchor == head }

  /// The UTF-16 range selected on a row's line, given the line's length. Nil when the row is outside.
  func range(onRow row: Int, lineLength: Int) -> Range<Int>? {
    guard rows.contains(row), !isEmpty else { return nil }
    if granularity == .line { return 0..<lineLength }
    let start = row == lowerBound.row ? min(lowerBound.offset, lineLength) : 0
    let end = row == upperBound.row ? min(upperBound.offset, lineLength) : lineLength
    return start..<max(start, end)
  }

  /// Whether the highlight runs on past the line's end, as it does for a line break inside the selection.
  func continuesPastEnd(ofRow row: Int) -> Bool {
    guard rows.contains(row), !isEmpty else { return false }
    return granularity == .line || row < upperBound.row
  }

  /// The selected text, one line per row that has a line on the selection's side.
  ///
  /// Filler, headers, collapsed rows, and notices are skipped. A line selection ends with a newline, like
  /// copying whole lines in a text editor. Nil when a needed line's text is not loaded yet.
  func text(in rows: [DiffRow], line: (DiffRow, DiffSide) -> String?) -> String? {
    guard !isEmpty else { return nil }
    var lines: [String] = []
    for index in self.rows where index < rows.count {
      let row = rows[index]
      guard row.cell(on: side) != nil else { continue }
      guard let text = line(row, side) else { return nil }
      if granularity == .line {
        lines.append(text)
        continue
      }
      let string = text as NSString
      guard let range = range(onRow: index, lineLength: string.length) else { continue }
      lines.append(string.substring(with: NSRange(location: range.lowerBound, length: range.count)))
    }
    let joined = lines.joined(separator: "\n")
    return granularity == .line && !lines.isEmpty ? joined + "\n" : joined
  }
}

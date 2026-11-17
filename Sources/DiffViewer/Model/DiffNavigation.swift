import Git

/// The current line: one side of one row. It acts as a cursor in the read-only view.
///
/// A cursor sits on a row that shows a line on its side, or on a collapsed or notice row, which span both
/// sides. It never sits on a file header or on filler. The side is kept on rows that span both sides, so
/// moving on returns to the same column. See docs/ux.md, "Keyboard".
nonisolated public struct DiffCursor: Hashable, Sendable {
  public var row: Int
  public var side: DiffSide

  public init(row: Int, side: DiffSide) {
    self.row = row
    self.side = side
  }
}

/// Where the cursor can go, as pure functions of a document's rows.
nonisolated enum DiffNavigation {
  /// Whether the cursor can sit on this side of a row. In the unified layout, every line is a stop, and the
  /// cursor takes the side of the line it lands on (see ``normalized(_:in:unified:)``).
  static func isStop(_ row: DiffRow, side: DiffSide, unified: Bool = false) -> Bool {
    switch row.kind {
    case .context, .change: row.line(on: side) != nil || (unified && row.line(on: side.other) != nil)
    case .collapsed, .notice: true
    case .fileHeader: false
    }
  }

  /// A cursor on the side its row draws in the unified layout: a changed line's own side, and the new side
  /// for an unchanged line, which draws only that side. So the side a comment or a range starts on is
  /// always the one on screen.
  static func normalized(_ cursor: DiffCursor, in rows: [DiffRow], unified: Bool) -> DiffCursor {
    guard unified, rows.indices.contains(cursor.row) else { return cursor }
    let row = rows[cursor.row]
    switch row.kind {
    case .context: return DiffCursor(row: cursor.row, side: .new)
    case .change: return row.line(on: cursor.side) == nil ? DiffCursor(row: cursor.row, side: cursor.side.other) : cursor
    case .fileHeader, .notice, .collapsed: return cursor
    }
  }

  /// The next stop below a row on a side, if any.
  static func stop(after row: Int, side: DiffSide, in rows: [DiffRow], unified: Bool = false) -> Int? {
    var index = row + 1
    while index < rows.count {
      if isStop(rows[index], side: side, unified: unified) { return index }
      index += 1
    }
    return nil
  }

  /// The next stop above a row on a side, if any.
  static func stop(before row: Int, side: DiffSide, in rows: [DiffRow], unified: Bool = false) -> Int? {
    var index = min(row, rows.count) - 1
    while index >= 0 {
      if isStop(rows[index], side: side, unified: unified) { return index }
      index -= 1
    }
    return nil
  }

  /// The first stop at or after a row on a side.
  static func stop(atOrAfter row: Int, side: DiffSide, in rows: [DiffRow], unified: Bool = false) -> Int? {
    guard row < rows.count else { return nil }
    return isStop(rows[max(0, row)], side: side, unified: unified)
      ? max(0, row) : stop(after: max(0, row), side: side, in: rows, unified: unified)
  }

  /// The first stop at or before a row on a side.
  static func stop(atOrBefore row: Int, side: DiffSide, in rows: [DiffRow], unified: Bool = false) -> Int? {
    guard row >= 0, !rows.isEmpty else { return nil }
    let row = min(row, rows.count - 1)
    return isStop(rows[row], side: side, unified: unified) ? row : stop(before: row, side: side, in: rows, unified: unified)
  }

  /// Moves the cursor down or up one stop. Nil at either end of the document.
  static func move(_ cursor: DiffCursor, by direction: Direction, in rows: [DiffRow], unified: Bool = false) -> DiffCursor? {
    let row =
      switch direction {
      case .down: stop(after: cursor.row, side: cursor.side, in: rows, unified: unified)
      case .up: stop(before: cursor.row, side: cursor.side, in: rows, unified: unified)
      }
    return row.map { normalized(DiffCursor(row: $0, side: cursor.side), in: rows, unified: unified) }
  }

  /// The cursor on the other side.
  ///
  /// It stays on the same row when that side has a line there. Otherwise it goes to the nearest row of the
  /// same file that does, preferring the row below on a tie. Nil when the file has no line on that side,
  /// such as the old side of an added file.
  static func switchSide(_ cursor: DiffCursor, to side: DiffSide, in document: DiffDocument) -> DiffCursor? {
    guard cursor.side != side else { return cursor }
    let rows = document.rows
    if isStop(rows[cursor.row], side: side) { return DiffCursor(row: cursor.row, side: side) }
    let file = document.files[rows[cursor.row].fileIndex].rows
    var distance = 1
    while cursor.row + distance < file.upperBound || cursor.row - distance >= file.lowerBound {
      let below = cursor.row + distance
      if below < file.upperBound, rows[below].line(on: side) != nil { return DiffCursor(row: below, side: side) }
      let above = cursor.row - distance
      if above >= file.lowerBound, rows[above].line(on: side) != nil { return DiffCursor(row: above, side: side) }
      distance += 1
    }
    return nil
  }

  /// The first stop of a file, on the preferred side if it has one there.
  static func firstStop(ofFile fileIndex: Int, preferring side: DiffSide, in document: DiffDocument) -> DiffCursor? {
    let rows = document.rows
    let range = document.files[fileIndex].rows
    if document.layout == .unified {
      guard let row = stop(atOrAfter: range.lowerBound, side: side, in: rows, unified: true), row < range.upperBound
      else { return nil }
      return normalized(DiffCursor(row: row, side: side), in: rows, unified: true)
    }
    for candidate in [side, side.other] {
      if let row = stop(atOrAfter: range.lowerBound, side: candidate, in: rows), row < range.upperBound {
        return DiffCursor(row: row, side: candidate)
      }
    }
    return nil
  }

  /// The first row of each change: a run of change rows, or a notice, which stands for a whole file.
  static func changeStarts(in rows: [DiffRow]) -> [Int] {
    var starts: [Int] = []
    for (index, row) in rows.enumerated() {
      switch row.kind {
      case .notice:
        starts.append(index)
      case .change:
        if index == 0 || rows[index - 1].kind != .change { starts.append(index) }
      case .fileHeader, .collapsed, .context:
        continue
      }
    }
    return starts
  }

  /// Where the cursor goes for a change that starts at a row: its first row with a line on the cursor's
  /// side, or the change's first row on the other side when the cursor's side is all filler.
  static func cursor(forChangeAt start: Int, preferring side: DiffSide, in rows: [DiffRow], unified: Bool = false) -> DiffCursor {
    if rows[start].kind == .notice { return DiffCursor(row: start, side: side) }
    // Unified, a change starts at its first line, removed or added.
    if unified { return normalized(DiffCursor(row: start, side: side), in: rows, unified: true) }
    var index = start
    while index < rows.count, rows[index].kind == .change, rows[index].fileIndex == rows[start].fileIndex {
      if rows[index].line(on: side) != nil { return DiffCursor(row: index, side: side) }
      index += 1
    }
    return DiffCursor(row: start, side: side.other)
  }

  /// The next or previous change from the cursor, skipping any change whose target is where the cursor is.
  static func change(
    from cursor: DiffCursor, direction: Direction, changeStarts: [Int], rows: [DiffRow], unified: Bool = false
  ) -> DiffCursor? {
    switch direction {
    case .down:
      // The first start after the cursor's row.
      var index = firstIndex(in: changeStarts, greaterThan: cursor.row)
      while index < changeStarts.count {
        let target = self.cursor(forChangeAt: changeStarts[index], preferring: cursor.side, in: rows, unified: unified)
        if target != cursor && target.row > cursor.row { return target }
        index += 1
      }
    case .up:
      var index = firstIndex(in: changeStarts, greaterThan: cursor.row) - 1
      while index >= 0 {
        let target = self.cursor(forChangeAt: changeStarts[index], preferring: cursor.side, in: rows, unified: unified)
        if target.row < cursor.row { return target }
        index -= 1
      }
    }
    return nil
  }

  /// The next file's first stop, or for `.up`, the start of the cursor's file when the cursor is past it,
  /// and otherwise the previous file's. Files without a stop, such as an empty new file, are skipped.
  static func file(from cursor: DiffCursor, direction: Direction, in document: DiffDocument) -> (file: Int, cursor: DiffCursor?)? {
    let current = document.rows[cursor.row].fileIndex
    switch direction {
    case .down:
      guard current + 1 < document.files.count else { return nil }
      return (current + 1, firstStop(ofFile: current + 1, preferring: cursor.side, in: document))
    case .up:
      if let start = firstStop(ofFile: current, preferring: cursor.side, in: document), start.row < cursor.row {
        return (current, start)
      }
      guard current > 0 else { return nil }
      return (current - 1, firstStop(ofFile: current - 1, preferring: cursor.side, in: document))
    }
  }

  private static func firstIndex(in sorted: [Int], greaterThan value: Int) -> Int {
    var low = 0
    var high = sorted.count
    while low < high {
      let middle = (low + high) / 2
      if sorted[middle] <= value { low = middle + 1 } else { high = middle }
    }
    return low
  }

  enum Direction: Hashable, Sendable {
    case up
    case down
  }
}

nonisolated extension DiffSide {
  /// The opposite side.
  public var other: DiffSide { self == .old ? .new : .old }
}

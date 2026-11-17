import Foundation

/// Side-by-side and unified layouts of one document (see docs/diff-model.md, "Layouts").
///
/// The two differ only in their change rows. Side by side, a run of removed lines and the run of added
/// lines after it are paired row by row. Unified, the same run is all its removed lines, one per row, then
/// all its added lines. Every other row is the same in both, so a document converts either way in one pass.
extension DiffDocument {
  public enum Layout: UInt8, Hashable, Sendable, CaseIterable {
    case sideBySide
    case unified
  }

  /// Where each row of a document went when it was laid out again: the row that shows its old-side line,
  /// and the row that shows its new-side line. Rows without lines, such as headers, map to their copy.
  public struct LayoutMap: Sendable {
    var old: [Int32]
    var new: [Int32]

    /// The row that shows what a previous row showed on a side, or on its other side when it has no line
    /// on that one.
    public func row(_ previous: Int, side: DiffSide) -> Int? {
      guard old.indices.contains(previous) else { return nil }
      let preferred = side == .old ? old[previous] : new[previous]
      let other = side == .old ? new[previous] : old[previous]
      return preferred >= 0 ? Int(preferred) : other >= 0 ? Int(other) : nil
    }
  }

  /// This document in another layout, and where each row went.
  ///
  /// A row whose lines are the same in both layouts keeps its id, which context, collapsed, and header
  /// rows always do. Change rows that are new get fresh ids from ``nextRowID``.
  public func laidOut(_ target: Layout) -> (document: DiffDocument, map: LayoutMap) {
    var old = [Int32](repeating: -1, count: rows.count)
    var new = [Int32](repeating: -1, count: rows.count)
    guard target != layout else {
      for index in rows.indices {
        old[index] = Int32(index)
        new[index] = Int32(index)
      }
      return (self, LayoutMap(old: old, new: new))
    }
    var result = self
    result.layout = target
    var newRows: [DiffRow] = []
    newRows.reserveCapacity(rows.count + rows.count / 4)
    var nextID = nextRowID
    // Where the rows from each unit of the source begin: a row that is not a change, or a change block.
    var unitStart = [Int32](repeating: -1, count: rows.count + 1)

    for (fileIndex, file) in files.enumerated() {
      let start = newRows.count
      var index = file.rows.lowerBound
      while index < file.rows.upperBound {
        unitStart[index] = Int32(newRows.count)
        guard rows[index].kind == .change else {
          old[index] = Int32(newRows.count)
          new[index] = Int32(newRows.count)
          newRows.append(rows[index])
          index += 1
          continue
        }
        // A change block: every change row up to the next row of another kind.
        var end = index
        while end < file.rows.upperBound, rows[end].kind == .change { end += 1 }
        let block = rows[index..<end]
        let oldLines = block.compactMap(\.oldLine)
        let newLines = block.compactMap(\.newLine)
        var idsByLines: [Pair: RowID] = [:]
        for row in block { idsByLines[Pair(old: row.oldLine, new: row.newLine)] = row.id }
        // Where each line of the block lands, for the map.
        var oldRow: [Int: Int] = [:]
        var newRow: [Int: Int] = [:]
        func append(old oldLine: Int?, new newLine: Int?) {
          let id: RowID
          if let kept = idsByLines.removeValue(forKey: Pair(old: oldLine, new: newLine)) {
            id = kept
          } else {
            id = nextID
            nextID = nextID.next
          }
          if let oldLine { oldRow[oldLine] = newRows.count }
          if let newLine { newRow[newLine] = newRows.count }
          newRows.append(DiffRow(id: id, kind: .change, fileIndex: fileIndex, oldLine: oldLine, newLine: newLine))
        }
        switch target {
        case .unified:
          for line in oldLines { append(old: line, new: nil) }
          for line in newLines { append(old: nil, new: line) }
        case .sideBySide:
          for offset in 0..<max(oldLines.count, newLines.count) {
            append(
              old: offset < oldLines.count ? oldLines[offset] : nil, new: offset < newLines.count ? newLines[offset] : nil)
          }
        }
        for source in index..<end {
          let row = rows[source]
          if let line = row.oldLine { old[source] = Int32(oldRow[line] ?? -1) }
          if let line = row.newLine { new[source] = Int32(newRow[line] ?? -1) }
        }
        index = end
      }
      result.files[fileIndex].rows = start..<newRows.count
      unitStart[file.rows.upperBound] = Int32(newRows.count)
      if case let .text(hunks) = file.content {
        result.files[fileIndex].content = .text(
          hunks: hunks.map { hunk in
            var hunk = hunk
            hunk.rows = Int(unitStart[hunk.rows.lowerBound])..<Int(unitStart[hunk.rows.upperBound])
            return hunk
          })
      }
    }
    result.rows = newRows
    result.nextRowID = nextID
    return (result, LayoutMap(old: old, new: new))
  }

  private struct Pair: Hashable {
    var old: Int?
    var new: Int?
  }

  /// A file's removed lines and the added lines paired with them, as side-by-side rows pair them, in
  /// either layout. Word-level highlights compare these pairs.
  public func pairedLines(file fileIndex: Int) -> [(old: Int, new: Int)] {
    var pairs: [(old: Int, new: Int)] = []
    let range = files[fileIndex].rows
    var index = range.lowerBound
    while index < range.upperBound {
      guard rows[index].kind == .change else {
        index += 1
        continue
      }
      var end = index
      while end < range.upperBound, rows[end].kind == .change { end += 1 }
      let block = rows[index..<end]
      switch layout {
      case .sideBySide:
        for row in block { if let old = row.oldLine, let new = row.newLine { pairs.append((old, new)) } }
      case .unified:
        pairs += zip(block.compactMap(\.oldLine), block.compactMap(\.newLine)).map { ($0, $1) }
      }
      index = end
    }
    return pairs
  }
}

import Foundation

@testable import Git

extension DiffDocument {
  /// Every way the document breaks the model's rules, as readable messages. Empty when consistent.
  ///
  /// With `contents`, it also checks that context rows and collapsed regions show the same text on both
  /// sides. The Git module's own tests can run this on documents built from real repositories.
  func consistencyProblems(contents: [ObjectID: FileContent] = [:]) -> [String] {
    var problems: [String] = []
    var ids = Set<RowID>()
    for row in rows where !ids.insert(row.id).inserted {
      problems.append("Row id \(row.id.rawValue) appears twice")
    }
    if let maximum = rows.map(\.id).max(), nextRowID <= maximum {
      problems.append("nextRowID \(nextRowID.rawValue) is not past the largest id \(maximum.rawValue)")
    }

    var expectedStart = 0
    var paths = Set<String>()
    for (fileIndex, file) in files.enumerated() {
      let name = file.path
      if !paths.insert(name).inserted { problems.append("\(name) appears twice") }
      if file.rows.lowerBound != expectedStart { problems.append("\(name) rows do not follow the previous file") }
      expectedStart = file.rows.upperBound
      if file.rows.isEmpty || rows[file.rows.lowerBound].kind != .fileHeader {
        problems.append("\(name) does not start with a header")
      }
      for index in file.rows where rows[index].fileIndex != fileIndex {
        problems.append("\(name) row \(index) names file \(rows[index].fileIndex)")
      }
      switch file.content {
      case .text:
        problems += textProblems(fileIndex: fileIndex, contents: contents)
      default:
        if file.rows.count != 2 || rows[file.rows.upperBound - 1].kind != .notice {
          problems.append("\(name) is not text, so it needs exactly a header and a notice")
        }
      }
    }
    if expectedStart != rows.count { problems.append("Rows after the last file: \(rows.count - expectedStart)") }
    return problems
  }

  private func textProblems(fileIndex: Int, contents: [ObjectID: FileContent]) -> [String] {
    let file = files[fileIndex]
    let name = file.path
    var problems: [String] = []
    // Each side's lines must be shown or hidden exactly once, in order.
    for side in DiffSide.allCases {
      guard let fileSide = file.side(side) else {
        if file.rows.contains(where: { rows[$0].line(on: side) != nil }) {
          problems.append("\(name) shows \(side) lines but has no \(side) side")
        }
        continue
      }
      var next = 1
      for index in file.rows.dropFirst() {
        let row = rows[index]
        let covered: ClosedRange<Int>?
        switch row.kind {
        case .collapsed:
          let hidden = hiddenLines(collapsedRow: index)
          covered = side == .old ? hidden.old : hidden.new
          if hidden.old?.count != hidden.new?.count {
            problems.append("\(name) row \(index) hides different counts on each side")
          }
        case .context, .change:
          covered = row.line(on: side).map { $0...$0 }
        case .fileHeader, .notice:
          problems.append("\(name) row \(index) is a \(row.kind) inside a text file")
          covered = nil
        }
        guard let covered else { continue }
        if covered.lowerBound != next {
          problems.append("\(name) \(side) line \(covered.lowerBound) at row \(index), expected \(next)")
        }
        next = covered.upperBound + 1
      }
      if next != fileSide.lineCount + 1 {
        problems.append("\(name) \(side) side ends at line \(next - 1) of \(fileSide.lineCount)")
      }
    }

    // Hunks must cover their rows, and agree with their headers.
    var previousEnd = file.rows.lowerBound + 1
    for hunk in file.hunks {
      if hunk.rows.lowerBound < previousEnd || hunk.rows.upperBound > file.rows.upperBound {
        problems.append("\(name) hunk rows \(hunk.rows) are out of order or outside the file")
      }
      previousEnd = hunk.rows.upperBound
      let oldShown = hunk.rows.filter { rows[$0].oldLine != nil }.count
      let newShown = hunk.rows.filter { rows[$0].newLine != nil }.count
      if oldShown != hunk.oldCount || newShown != hunk.newCount {
        problems.append("\(name) hunk \(hunk.oldStart),\(hunk.oldCount) shows \(oldShown) and \(newShown) lines")
      }
    }

    // Unchanged lines must read the same on both sides, or the same but for whitespace when it is ignored.
    let ignoresWhitespace = self.ignoresWhitespace
    func same(_ a: String, _ b: String) -> Bool {
      ignoresWhitespace ? a.filter { !$0.isWhitespace } == b.filter { !$0.isWhitespace } : a == b
    }
    if let oldID = file.old?.blob, let newID = file.new?.blob, let old = contents[oldID], let new = contents[newID] {
      for index in file.rows {
        let row = rows[index]
        switch row.kind {
        case .context:
          if let oldLine = row.oldLine, let newLine = row.newLine, !same(old.line(oldLine), new.line(newLine)) {
            problems.append("\(name) context row \(index) differs between sides")
          }
        case .collapsed:
          let hidden = hiddenLines(collapsedRow: index)
          if let oldLines = hidden.old, let newLines = hidden.new,
            !zip(oldLines, newLines).allSatisfy({ same(old.line($0), new.line($1)) })
          {
            problems.append("\(name) collapsed row \(index) hides different text on each side")
          }
        default:
          break
        }
      }
    }
    return problems
  }
}

import Foundation
import Testing

@testable import Git

@Suite struct DiffDocumentBuilderTests {
  let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree)

  func side(_ path: String, lines: Int, mode: FileMode = .regular) -> FileSide {
    FileSide(path: path, mode: mode, blob: ObjectID(String(repeating: "b", count: 40)), lineCount: lines)
  }

  struct Shape: Equatable, CustomStringConvertible {
    var kind: DiffRow.Kind
    var old: Int?
    var new: Int?
    var description: String { "\(kind) \(old.map(String.init) ?? "-") \(new.map(String.init) ?? "-")" }
  }

  func shapes(_ document: DiffDocument) -> [Shape] {
    document.rows.map { Shape(kind: $0.kind, old: $0.oldLine, new: $0.newLine) }
  }

  @Test func pairsRemovedAndAddedLinesWithFiller() {
    var builder = DiffDocumentBuilder(comparison: comparison)
    // Old: 20 lines. Lines 9 and 10 become three new lines.
    builder.appendTextFile(
      status: .modified, old: side("a.swift", lines: 20), new: side("a.swift", lines: 21),
      hunks: [
        .init(
          oldStart: 8, oldCount: 4, newStart: 8, newCount: 5,
          lines: [.context, .removed, .removed, .added, .added, .added, .context])
      ])
    let document = builder.build()
    #expect(
      shapes(document) == [
        Shape(kind: .fileHeader), Shape(kind: .collapsed, old: 1, new: 1),
        Shape(kind: .context, old: 8, new: 8),
        Shape(kind: .change, old: 9, new: 9), Shape(kind: .change, old: 10, new: 10),
        Shape(kind: .change, old: nil, new: 11),
        Shape(kind: .context, old: 11, new: 12),
        Shape(kind: .collapsed, old: 12, new: 13),
      ])
    #expect(document.hiddenLines(collapsedRow: 1).old == 1...7)
    #expect(document.hiddenLines(collapsedRow: 7).new == 13...21)
    #expect(document.rows[5].cell(on: .old) == nil)
    #expect(document.rows[5].cell(on: .new) == DiffRow.Cell(line: 11, role: .added))
    #expect(document.rows[3].cell(on: .old) == DiffRow.Cell(line: 9, role: .removed))
    #expect(document.consistencyProblems() == [])
  }

  @Test func addedAndDeletedFilesHaveNoCollapsedRows() {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: side("new.swift", lines: 2),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    builder.appendTextFile(
      status: .deleted, old: side("old.swift", lines: 1), new: nil,
      hunks: [.init(oldStart: 1, oldCount: 1, newStart: 0, newCount: 0, lines: [.removed])])
    let document = builder.build()
    #expect(
      shapes(document) == [
        Shape(kind: .fileHeader), Shape(kind: .change, new: 1), Shape(kind: .change, new: 2),
        Shape(kind: .fileHeader), Shape(kind: .change, old: 1),
      ])
    #expect(document.files.map(\.rows) == [0..<3, 3..<5])
    #expect(document.consistencyProblems() == [])
  }

  @Test func pureInsertionAtTheEndLeavesNoTrailingGap() {
    var builder = DiffDocumentBuilder(comparison: comparison)
    // Two lines appended after line 5 of a 5-line file, with three lines of context.
    builder.appendTextFile(
      status: .modified, old: side("a.txt", lines: 5), new: side("a.txt", lines: 7),
      hunks: [.init(oldStart: 3, oldCount: 3, newStart: 3, newCount: 5, lines: [.context, .context, .context, .added, .added])])
    let document = builder.build()
    // Lines 1 and 2 are too few to collapse, so they show.
    #expect(document.rows.map(\.kind) == [.fileHeader, .context, .context, .context, .context, .context, .change, .change])
    #expect(document.consistencyProblems() == [])
  }

  @Test func noticesAndIDs() {
    var builder = DiffDocumentBuilder(comparison: comparison, generation: 3, firstRowID: RowID(100))
    builder.appendFile(status: .modified, old: side("a.png", lines: 0), new: side("a.png", lines: 0), content: .binary)
    let document = builder.build()
    #expect(document.generation == 3)
    #expect(document.rows.map(\.kind) == [.fileHeader, .notice])
    #expect(document.rows.map(\.id) == [RowID(100), RowID(101)])
    #expect(document.nextRowID == RowID(102))
    #expect(document.consistencyProblems() == [])
  }
}

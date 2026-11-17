import Foundation
import Testing

@testable import Git

/// Short unchanged regions shown in full, and lines the reader reveals (see docs/diff-model.md, "Expanded
/// context").
@Suite struct RevealedLinesTests {
  let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree)

  func side(_ path: String, lines: Int, blob: Character = "b") -> FileSide {
    FileSide(path: path, mode: .regular, blob: ObjectID(String(repeating: blob, count: 40)), lineCount: lines)
  }

  struct Shape: Equatable, CustomStringConvertible {
    var kind: DiffRow.Kind
    var old: Int?
    var new: Int?
    init(_ kind: DiffRow.Kind, _ old: Int? = nil, _ new: Int? = nil) {
      self.kind = kind
      self.old = old
      self.new = new
    }
    var description: String { "\(kind) \(old.map(String.init) ?? "-") \(new.map(String.init) ?? "-")" }
  }

  func shapes(_ document: DiffDocument, file: Int = 0) -> [Shape] {
    document.rows[document.files[file].rows].map { Shape($0.kind, $0.oldLine, $0.newLine) }
  }

  /// A 100-line file whose line 50 changed, then an added file: the region above the change is lines
  /// 1–46, and the one below is 54–100, with two lines added above line 50.
  var document: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .modified, old: side("a.swift", lines: 100), new: side("a.swift", lines: 102, blob: "c"),
      hunks: [
        .init(
          oldStart: 47, oldCount: 7, newStart: 47, newCount: 9,
          lines: [.context, .context, .context, .removed, .added, .added, .added, .context, .context, .context])
      ])
    builder.appendTextFile(
      status: .added, old: nil, new: side("b.swift", lines: 2, blob: "d"),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    return builder.build()
  }

  // MARK: Short regions

  @Test(arguments: [1, 2, 3])
  func regionsShorterThanFourLinesAreShown(_ gap: Int) {
    var builder = DiffDocumentBuilder(comparison: comparison)
    // A change at line 1 and one at line 3 + gap, with `gap` unchanged lines between them and after.
    let lines = 2 + gap * 2
    builder.appendTextFile(
      status: .modified, old: side("a", lines: lines), new: side("a", lines: lines),
      hunks: [
        .init(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: [.removed, .added]),
        .init(oldStart: 2 + gap, oldCount: 1, newStart: 2 + gap, newCount: 1, lines: [.removed, .added]),
      ])
    let document = builder.build()
    #expect(!document.rows.contains { $0.kind == .collapsed })
    #expect(document.rows.count { $0.kind == .context } == gap * 2)
    #expect(document.consistencyProblems() == [])
  }

  @Test func aRegionOfFourLinesCollapses() {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .modified, old: side("a", lines: 5), new: side("a", lines: 5),
      hunks: [.init(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: [.removed, .added])])
    let document = builder.build()
    #expect(shapes(document) == [Shape(.fileHeader), Shape(.change, 1, 1), Shape(.collapsed, 2, 2)])
    #expect(document.hiddenLines(collapsedRow: 2).old == 2...5)
  }

  @Test func aShortRenamedFileIsShownInFull() {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .renamed(from: "old", similarity: 100), old: side("old", lines: 2), new: side("new", lines: 2), hunks: [])
    #expect(shapes(builder.build()) == [Shape(.fileHeader), Shape(.context, 1, 1), Shape(.context, 2, 2)])
  }

  // MARK: Revealing

  @Test func revealingTheFirstLinesSplitsTheRegion() {
    let before = document
    let after = before.revealing([0: [1..<21]])
    let rows = shapes(after)
    #expect(rows[1] == Shape(.context, 1, 1))
    #expect(rows[20] == Shape(.context, 20, 20))
    #expect(rows[21] == Shape(.collapsed, 21, 21))
    #expect(after.hiddenLines(collapsedRow: 21).old == 21...46)
    #expect(after.revealedLines == [0: [1..<21]])
    #expect(after.consistencyProblems() == [])
    // The hunk moved with its rows, and so did the next file.
    #expect(after.files[0].hunks[0].rows == before.files[0].hunks[0].rows.lowerBound + 20..<before.files[0].hunks[0].rows.upperBound + 20)
    #expect(after.rows[after.files[0].hunks[0].rows.lowerBound] == before.rows[before.files[0].hunks[0].rows.lowerBound])
    #expect(after.files[1].rows.count == before.files[1].rows.count)
    #expect(after.rows[after.files[1].rows] == before.rows[before.files[1].rows])
  }

  @Test func revealingTheLastLinesKeepsTheNewSideOffset() {
    let after = document.revealing([0: [91..<101]])
    let rows = shapes(after)
    // Lines below the change are two further down on the new side.
    #expect(rows.last == Shape(.context, 100, 102))
    #expect(rows[rows.count - 11] == Shape(.collapsed, 54, 56))
    #expect(after.hiddenLines(collapsedRow: after.files[0].rows.upperBound - 11).new == 56...92)
    #expect(after.consistencyProblems() == [])
  }

  @Test func revealingTheMiddleLeavesTwoCollapsedRows() {
    let after = document.revealing([0: [10..<20]])
    let collapsed = after.files[0].rows.filter { after.rows[$0].kind == .collapsed }
    #expect(collapsed.count == 3)
    #expect(after.hiddenLines(collapsedRow: collapsed[0]).old == 1...9)
    #expect(after.hiddenLines(collapsedRow: collapsed[1]).old == 20...46)
    #expect(after.consistencyProblems() == [])
  }

  @Test func aRemainderTooShortToCollapseIsShown() {
    // Lines 1–43 leave 44–46, three lines, which show rather than collapse.
    let after = document.revealing([0: [1..<44]])
    #expect(shapes(after)[1...49].allSatisfy { $0.kind == .context })
    #expect(after.consistencyProblems() == [])
  }

  @Test func newRowsGetFreshIDsAndOthersKeepTheirs() {
    let before = document
    let after = before.revealing([0: [1..<47]])
    let beforeIDs = Set(before.rows.map(\.id))
    let fresh = after.rows.filter { !beforeIDs.contains($0.id) }
    #expect(fresh.count == 46)
    #expect(fresh.allSatisfy { $0.id >= before.nextRowID })
    #expect(after.nextRowID == RowID(before.nextRowID.rawValue + 46))
    // The collapsed row is gone; every other row keeps its id.
    #expect(after.rows.count == before.rows.count + 45)
  }

  @Test func revealingLinesAlreadyShownChangesNothing() {
    let once = document.revealing([0: [1..<47]])
    let twice = once.revealing([0: [5..<10]])
    #expect(twice.rows == once.rows)
    #expect(twice.nextRowID == once.nextRowID)
    // Lines in a hunk, out of range, or in a file without an old side are ignored.
    let ignored = document.revealing([0: [48..<50, 500..<600], 1: [1..<2]])
    #expect(ignored.rows == document.rows)
    #expect(ignored.revealedLines == [0: [48..<50]])
  }

  @Test func revealedRangesMerge() {
    let after = document.revealing([0: [1..<5]]).revealing([0: [5..<9, 30..<35]])
    #expect(after.revealedLines == [0: [1..<9, 30..<35]])
    #expect(after.consistencyProblems() == [])
  }

  @Test func aReloadCarriesRevealedLinesByPath() {
    let revealed = document.revealing([0: [1..<21]])
    // The same comparison loaded again, with its files in another order and fresh ids.
    var builder = DiffDocumentBuilder(comparison: comparison, generation: 1, firstRowID: revealed.nextRowID)
    builder.appendTextFile(
      status: .added, old: nil, new: side("0.swift", lines: 1, blob: "e"),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    builder.appendTextFile(
      status: .modified, old: side("a.swift", lines: 100), new: side("a.swift", lines: 102, blob: "c"),
      hunks: [
        .init(
          oldStart: 47, oldCount: 7, newStart: 47, newCount: 9,
          lines: [.context, .context, .context, .removed, .added, .added, .added, .context, .context, .context])
      ])
    let carried = builder.build().carryingRevealedLines(from: revealed)
    #expect(carried.revealedLines == [1: [1..<21]])
    #expect(shapes(carried, file: 1)[1] == Shape(.context, 1, 1))
    #expect(carried.consistencyProblems() == [])
  }

  @Test func piecesShowShortHiddenParts() {
    let pieces = DiffDocument.pieces(of: 1..<30, revealed: [3..<10, 12..<20])
    #expect(pieces.map(\.lines) == [1..<20, 20..<30])
    #expect(pieces.map(\.shown) == [true, false])
  }
}

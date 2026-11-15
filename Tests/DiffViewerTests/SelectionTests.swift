import Git
import Testing

@testable import DiffViewer

@Suite struct SelectionTests {
  let rows = Fixture.document.rows

  @Test func lineSelectionCopiesWholeLinesAndSkipsFiller() {
    let old = DiffSelection.lines(side: .old, from: 2, to: 5)
    #expect(old.text(in: rows, line: Fixture.line) == "old 5\nold 6\nold 7\nold 8\n")
    // Row 4 is filler on the new side.
    let new = DiffSelection.lines(side: .new, from: 5, to: 2)
    #expect(new.text(in: rows, line: Fixture.line) == "new 5\nnew 6\nnew 7\n")
  }

  @Test func lineSelectionSkipsCollapsedRowsHeadersAndNotices() {
    let selection = DiffSelection.lines(side: .new, from: 6, to: 13)
    #expect(selection.text(in: rows, line: Fixture.line) == "new 8\nlet b = 1\nlet c = 2\nlet d = 3\n")
  }

  @Test func characterSelectionTakesPartsOfTheEndLines() {
    let selection = DiffSelection(
      side: .new, anchor: TextPosition(row: 2, offset: 2), head: TextPosition(row: 5, offset: 3), granularity: .character)
    #expect(selection.text(in: rows, line: Fixture.line) == "w 5\nnew 6\nnew")
  }

  @Test func characterSelectionWorksBackwards() {
    let selection = DiffSelection(
      side: .old, anchor: TextPosition(row: 3, offset: 3), head: TextPosition(row: 2, offset: 4), granularity: .character)
    #expect(selection.lowerBound == TextPosition(row: 2, offset: 4))
    #expect(selection.text(in: rows, line: Fixture.line) == "5\nold")
  }

  @Test func offsetsPastTheEndOfALineAreClamped() {
    let selection = DiffSelection(
      side: .old, anchor: TextPosition(row: 2, offset: 99), head: TextPosition(row: 3, offset: 99), granularity: .character)
    #expect(selection.text(in: rows, line: Fixture.line) == "\nold 6")
  }

  @Test func anEmptySelectionHasNoText() {
    let selection = DiffSelection(
      side: .old, anchor: TextPosition(row: 2, offset: 1), head: TextPosition(row: 2, offset: 1), granularity: .character)
    #expect(selection.isEmpty)
    #expect(selection.text(in: rows, line: Fixture.line) == nil)
    #expect(selection.range(onRow: 2, lineLength: 5) == nil)
  }

  @Test func missingTextMeansNoCopyYet() {
    let selection = DiffSelection.lines(side: .new, from: 2, to: 3)
    #expect(selection.text(in: rows, line: { _, _ in nil }) == nil)
  }

  @Test func highlightRangesPerRow() {
    let selection = DiffSelection(
      side: .new, anchor: TextPosition(row: 2, offset: 2), head: TextPosition(row: 5, offset: 3), granularity: .character)
    #expect(selection.range(onRow: 2, lineLength: 5) == 2..<5)
    #expect(selection.range(onRow: 3, lineLength: 5) == 0..<5)
    #expect(selection.range(onRow: 5, lineLength: 5) == 0..<3)
    #expect(selection.range(onRow: 6, lineLength: 5) == nil)
    #expect(selection.continuesPastEnd(ofRow: 2))
    #expect(!selection.continuesPastEnd(ofRow: 5))
    #expect(DiffSelection.lines(side: .new, from: 2, to: 2).continuesPastEnd(ofRow: 2))
  }
}

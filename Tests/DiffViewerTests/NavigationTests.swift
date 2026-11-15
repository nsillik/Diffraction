import Git
import Testing

@testable import DiffViewer

@Suite struct NavigationTests {
  let document = Fixture.document
  var rows: [DiffRow] { document.rows }

  @Test func stopsAreLinesOnTheSideAndRowsSpanningBoth() {
    let stops = { (side: DiffSide) in rows.indices.filter { DiffNavigation.isStop(rows[$0], side: side) } }
    #expect(stops(.old) == [1, 2, 3, 4, 5, 6, 7, 13])
    #expect(stops(.new) == [1, 2, 3, 5, 6, 7, 9, 10, 11, 13])
  }

  @Test func movingSkipsFillerAndHeaders() {
    func move(_ row: Int, _ side: DiffSide, _ direction: DiffNavigation.Direction) -> Int? {
      DiffNavigation.move(DiffCursor(row: row, side: side), by: direction, in: rows)?.row
    }
    #expect(move(3, .new, .down) == 5)
    #expect(move(3, .old, .down) == 4)
    #expect(move(7, .new, .down) == 9)
    #expect(move(7, .old, .down) == 13)
    #expect(move(9, .new, .up) == 7)
    #expect(move(13, .new, .down) == nil)
    #expect(move(1, .new, .up) == nil)
  }

  @Test func switchingSidesStaysOnTheRowWhenItCan() {
    #expect(DiffNavigation.switchSide(DiffCursor(row: 3, side: .new), to: .old, in: document) == DiffCursor(row: 3, side: .old))
    #expect(DiffNavigation.switchSide(DiffCursor(row: 7, side: .new), to: .old, in: document) == DiffCursor(row: 7, side: .old))
  }

  @Test func switchingToFillerGoesToTheNearestLinePreferringBelow() {
    // Rows 3 and 5 are both one away from row 4; below wins.
    #expect(DiffNavigation.switchSide(DiffCursor(row: 4, side: .old), to: .new, in: document) == DiffCursor(row: 5, side: .new))
  }

  @Test func switchingToASideTheFileLacksDoesNothing() {
    #expect(DiffNavigation.switchSide(DiffCursor(row: 10, side: .new), to: .old, in: document) == nil)
  }

  @Test func changesStartAtRunsOfChangeRowsAndNotices() {
    #expect(DiffNavigation.changeStarts(in: rows) == [3, 9, 13])
  }

  @Test func nextAndPreviousChange() {
    let starts = DiffNavigation.changeStarts(in: rows)
    func go(_ row: Int, _ side: DiffSide, _ direction: DiffNavigation.Direction) -> DiffCursor? {
      DiffNavigation.change(from: DiffCursor(row: row, side: side), direction: direction, changeStarts: starts, rows: rows)
    }
    #expect(go(2, .new, .down) == DiffCursor(row: 3, side: .new))
    #expect(go(3, .new, .down) == DiffCursor(row: 9, side: .new))
    // The added file has no old side, so the cursor crosses to the new side.
    #expect(go(3, .old, .down) == DiffCursor(row: 9, side: .new))
    #expect(go(9, .new, .down) == DiffCursor(row: 13, side: .new))
    #expect(go(13, .new, .down) == nil)
    #expect(go(9, .new, .up) == DiffCursor(row: 3, side: .new))
    // Inside a change, previous goes to its start first.
    #expect(go(4, .old, .up) == DiffCursor(row: 3, side: .old))
    #expect(go(3, .new, .up) == nil)
  }

  @Test func nextAndPreviousFile() {
    func go(_ row: Int, _ direction: DiffNavigation.Direction) -> Int? {
      DiffNavigation.file(from: DiffCursor(row: row, side: .new), direction: direction, in: document)?.file
    }
    #expect(DiffNavigation.file(from: DiffCursor(row: 2, side: .new), direction: .down, in: document)?.cursor == DiffCursor(row: 9, side: .new))
    #expect(go(2, .down) == 1)
    #expect(go(13, .down) == nil)
    // Past the start of its file, previous goes to that start.
    #expect(DiffNavigation.file(from: DiffCursor(row: 5, side: .new), direction: .up, in: document)?.cursor == DiffCursor(row: 1, side: .new))
    #expect(go(5, .up) == 0)
    #expect(go(9, .up) == 0)
    #expect(go(1, .up) == nil)
  }

  @Test func aFileStartsAtItsFirstStopOnThePreferredSide() {
    #expect(DiffNavigation.firstStop(ofFile: 1, preferring: .old, in: document) == DiffCursor(row: 9, side: .new))
    #expect(DiffNavigation.firstStop(ofFile: 2, preferring: .old, in: document) == DiffCursor(row: 13, side: .old))
  }
}

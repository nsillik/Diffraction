import CoreGraphics
import Testing

@testable import DiffViewer

/// Row tops for the fixture with its metrics: 0, 30, 44, 54, 64, 74, 84, 94, 108, 138, 148, 158, 168, 198,
/// and 222 at the end.
@Suite struct RowLayoutTests {
  let layout = RowLayout(document: Fixture.document, metrics: Fixture.metrics)

  @Test func topsArePrefixSumsOfHeightsByKind() {
    #expect(layout.rowCount == 14)
    #expect((0...14).map { layout.tops[$0] } == [0, 30, 44, 54, 64, 74, 84, 94, 108, 138, 148, 158, 168, 198, 222])
    #expect(layout.height == 222)
    #expect(layout.height(of: 0) == 30)
    #expect(layout.height(of: 1) == 14)
    #expect(layout.height(of: 13) == 24)
    #expect(layout.headerRows == [0, 8, 12])
    #expect(layout.file(of: 10) == 1)
  }

  @Test func rowAtAPointClampsToTheEnds() {
    #expect(layout.row(at: -5) == 0)
    #expect(layout.row(at: 0) == 0)
    #expect(layout.row(at: 29.9) == 0)
    #expect(layout.row(at: 30) == 1)
    #expect(layout.row(at: 221) == 13)
    #expect(layout.row(at: 500) == 13)
  }

  @Test func anEmptyDocumentHasNoRows() {
    let empty = RowLayout(rows: [], headerRows: [], metrics: Fixture.metrics)
    #expect(empty.row(at: 0) == nil)
    #expect(empty.rows(overlapping: 0, 100) == 0..<0)
    #expect(empty.stickyHeader(atTop: 0) == nil)
  }

  @Test func overlappingRowsIncludePartlyVisibleOnes() {
    #expect(layout.rows(overlapping: 50, 70) == 2..<5)
    // A row starting exactly at the bottom edge is not visible.
    #expect(layout.rows(overlapping: 54, 64) == 3..<4)
    #expect(layout.rows(overlapping: 0, 1_000) == 0..<14)
  }

  @Test func rowsWithinExcludePartlyVisibleOnes() {
    #expect(layout.rows(within: 50, 80) == 3..<5)
    #expect(layout.rows(within: 54, 64) == 3..<4)
    #expect(layout.rows(within: 55, 60) == 4..<4)
  }

  @Test func stickyHeaderIsTheFileAtTheTop() {
    #expect(layout.stickyHeader(atTop: 0) == StickyHeader(fileIndex: 0, headerRow: 0, offset: 0))
    #expect(layout.stickyHeader(atTop: 60) == StickyHeader(fileIndex: 0, headerRow: 0, offset: 0))
    #expect(layout.stickyHeader(atTop: 108) == StickyHeader(fileIndex: 1, headerRow: 8, offset: 0))
    #expect(layout.stickyHeader(atTop: 200) == StickyHeader(fileIndex: 2, headerRow: 12, offset: 0))
  }

  @Test func theNextHeaderPushesTheStickyHeaderUp() {
    // The next header is 18 points below the top, within one header height.
    #expect(layout.stickyHeader(atTop: 90) == StickyHeader(fileIndex: 0, headerRow: 0, offset: -12))
    #expect(layout.stickyHeader(atTop: 150) == StickyHeader(fileIndex: 1, headerRow: 8, offset: -12))
    #expect(layout.stickyHeader(atTop: 107) == StickyHeader(fileIndex: 0, headerRow: 0, offset: -29))
  }

  @Test func revealingARowScrollsAsLittleAsPossible() {
    // Below the viewport: scroll until its bottom shows.
    #expect(layout.scrollTarget(revealing: 3, viewportTop: 0, viewportHeight: 60, topObscured: 30, margin: 0) == 4)
    // Under the sticky header: scroll until its top clears the header.
    #expect(layout.scrollTarget(revealing: 1, viewportTop: 50, viewportHeight: 60, topObscured: 30, margin: 0) == 0)
    // Already visible.
    #expect(layout.scrollTarget(revealing: 2, viewportTop: 0, viewportHeight: 100, topObscured: 30, margin: 0) == nil)
    // A margin keeps context below the row, at most half the usable height.
    #expect(layout.scrollTarget(revealing: 5, viewportTop: 0, viewportHeight: 100, topObscured: 30, margin: 40) == 14)
    // At the top of the document there is nowhere to scroll.
    #expect(layout.scrollTarget(revealing: 3, viewportTop: 0, viewportHeight: 100, topObscured: 30, margin: 40) == nil)
    // Never past the end.
    #expect(layout.scrollTarget(revealing: 13, viewportTop: 0, viewportHeight: 100, topObscured: 30, margin: 40) == 122)
  }

  @Test func revealingAtTheTopLeavesRoomForTheStickyHeader() {
    #expect(layout.scrollTarget(revealingAtTop: 8) == 108)
    #expect(layout.scrollTarget(revealingAtTop: 9) == 108)
    #expect(layout.scrollTarget(revealingAtTop: 1) == 0)
  }

  @Test func theReadingRowIsAThirdDownOrTheLastRowAtTheBottom() {
    let layout = RowLayout(document: Fixture.document, metrics: Fixture.metrics)
    // A third of the way down a 60-point viewport at the top.
    #expect(layout.readingRow(viewportTop: 0, height: 60, fraction: 1.0 / 3) == layout.row(at: 20))
    // Scrolled to the bottom, the last row, wherever the reading line is.
    let bottom = layout.height - 60
    #expect(layout.readingRow(viewportTop: bottom, height: 60, fraction: 1.0 / 3) == layout.rowCount - 1)
    #expect(layout.row(at: bottom + 20) != layout.rowCount - 1)
    // A document that fits in the viewport is not "scrolled to the bottom".
    #expect(layout.readingRow(viewportTop: 0, height: layout.height + 100, fraction: 1.0 / 3) == layout.row(at: (layout.height + 100) / 3))
  }
}

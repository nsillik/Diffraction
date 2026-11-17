import AppKit
import CoreText
import Git
import Testing

@testable import DiffViewer

/// The diff's font face and size (see docs/ux.md, "Text size").
@MainActor
@Suite struct DiffFontTests {
  @Test func sizesStepThroughTheListAndStopAtItsEnds() {
    #expect(DiffFont.bigger(than: 12) == 13)
    #expect(DiffFont.bigger(than: 16) == 18)
    #expect(DiffFont.bigger(than: 32) == nil)
    #expect(DiffFont.smaller(than: 12) == 11)
    #expect(DiffFont.smaller(than: 9) == nil)
    // A size written by hand, or out of range, snaps to the nearest step.
    #expect(DiffFont(size: 17).size == 16 || DiffFont(size: 17).size == 18)
    #expect(DiffFont(size: 3).size == 9)
    #expect(DiffFont(size: 400).size == 32)
    #expect(DiffFont(size: .nan).size == 12)
    #expect(DiffFont(family: "", size: 12).family == nil)
  }

  @Test func theStandardFontKeepsTheSizesTheViewHadBefore() {
    let metrics = DiffMetrics()
    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) as CTFont
    #expect(metrics.lineHeight == ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) + 5)
    #expect(metrics.rows.headerHeight == 34)
    #expect(metrics.markWidth == 16)
    #expect(metrics.headerFontSize == 12)
    let numbers = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular) as CTFont
    #expect(CTFontCopyPostScriptName(metrics.gutterFont) as String == CTFontCopyPostScriptName(numbers) as String)
    #expect(CTFontGetSize(metrics.gutterFont) == 11)
  }

  @Test func everythingScalesWithTheSize() {
    let standard = DiffMetrics()
    let large = DiffMetrics(font: DiffFont(size: 28))
    #expect(large.lineHeight > standard.lineHeight * 1.8)
    #expect(large.advance > standard.advance * 2)
    #expect(large.gutterAdvance > standard.gutterAdvance * 2)
    #expect(large.rows.headerHeight > standard.rows.headerHeight)
    #expect(large.rows.collapsedHeight == large.lineHeight + 8)
    #expect(large.rows.noticeHeight == large.lineHeight * 2 + 8)
    #expect(large.markWidth > standard.markWidth)
    // The bold mark fits its column at every size.
    for size in DiffFont.sizes {
      let metrics = DiffMetrics(font: DiffFont(size: size))
      let mark = CTLineCreateWithAttributedString(
        NSAttributedString(string: "+", attributes: [.init(kCTFontAttributeName as String): metrics.boldFont]))
      #expect(CGFloat(CTLineGetTypographicBounds(mark, nil, nil, nil)) < metrics.markWidth - 2)
    }
  }

  @Test func aFixedPitchFamilyIsUsedAndAnyOtherFallsBack() {
    let menlo = DiffMetrics(font: DiffFont(family: "Menlo", size: 14))
    #expect(CTFontCopyFamilyName(menlo.font) as String == "Menlo")
    #expect(CTFontGetSize(menlo.font) == 14)
    #expect(CTFontGetSymbolicTraits(menlo.boldFont).contains(.traitBold))
    let system = CTFontCopyFamilyName(DiffMetrics().font) as String
    // Not fixed-pitch, so ASCII could not be placed by one advance.
    #expect(CTFontCopyFamilyName(DiffMetrics(font: DiffFont(family: "Helvetica")).font) as String == system)
    #expect(CTFontCopyFamilyName(DiffMetrics(font: DiffFont(family: "No Such Font 7")).font) as String == system)
  }

  @Test func settingsListsFixedPitchFamiliesOnly() async {
    let families = await DiffFont.fixedPitchFamilies()
    #expect(families.contains("Menlo"))
    #expect(!families.contains("Helvetica"))
    #expect(families.allSatisfy { !$0.hasPrefix(".") })
  }
}

extension DiffViewTests {
  @Test func aNewFontRelaysEveryRowAndKeepsTheTopRowAtTheReadingLine() async {
    let (model, scrollView, _) = makeView(Self.document(lines: 300))
    await model.settle()
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.top(of: 100) + 7, forCommand: false)
    let top = view.layout.row(at: scrollView.readingViewport.minY)!
    let offset = view.layout.top(of: top) - scrollView.readingViewport.minY

    scrollView.font = DiffFont(size: 24)

    let metrics = view.metrics
    #expect(metrics.diffFont.size == 24)
    #expect(view.layout.height(of: 5) == metrics.lineHeight)
    #expect(view.layout.height(of: 0) == metrics.rows.headerHeight)
    // The row the reader was reading sits the same distance below the taller sticky header.
    #expect(view.layout.top(of: top) - scrollView.readingViewport.minY == offset)
    // Every tiled row drew again at the new height, and headers took the new size.
    for row in view.tiledRowViews {
      #expect(row.drawnTextKey(.new)?.height == metrics.lineHeight)
    }
    #expect(view.tiledHeaderViews.allSatisfy { $0.fontSize == 24 })
    #expect(view.renderer.typeset.size.lines <= view.tiledRowViews.count * 2)
  }

  @Test func aNewFontKeepsTheCursorWhereItWasOnScreen() async {
    let (model, scrollView, _) = makeView(Self.document(lines: 300))
    await model.settle()
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.top(of: 60), forCommand: false)
    model.click(row: 70, side: .new)
    let offset = view.layout.top(of: 70) - scrollView.readingViewport.minY

    scrollView.font = DiffFont(size: 16)

    #expect(model.cursor?.row == 70)
    #expect(view.layout.top(of: 70) - scrollView.readingViewport.minY == offset)
  }

  @Test func theSameFontChangesNothing() async {
    let (model, scrollView, _) = makeView(Self.document(lines: 300))
    await model.settle()
    let view = scrollView.diffView
    let replacements = view.replacements
    let updates = view.rowUpdates

    scrollView.font = .standard

    #expect(view.replacements == replacements)
    #expect(view.rowUpdates == updates)
  }

  @Test func linesTypesetAgainInTheNewFont() async throws {
    let (model, scrollView, _) = makeView(Self.document(lines: 300))
    await model.settle()
    let view = scrollView.diffView
    func width() throws -> CGFloat {
      let source = try #require(view.drawnLine(row: model.document.rows[5], side: .new))
      let key = TypesetCache.Key(blob: source.content.id, line: source.line, highlighted: source.highlight != nil)
      return try #require(view.typesetLine(key)).width
    }
    let standard = try width()
    let gutter = view.columns.gutterWidth

    scrollView.font = DiffFont(size: 24)

    #expect(try width() > standard * 1.9)
    #expect(view.columns.gutterWidth > gutter)
  }
}

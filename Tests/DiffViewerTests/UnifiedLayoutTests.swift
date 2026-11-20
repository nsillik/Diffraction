import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// The unified layout: navigation, switching layouts, word changes, and the view (see docs/ux.md,
/// "Layouts").
///
/// Unified, the fixture's rows are:
///
/// | Row | Kind | Old | New |
/// |---|---|---|---|
/// | 0 | header, a.swift | | |
/// | 1 | collapsed | 1 | 1 |
/// | 2 | context | 5 | 5 |
/// | 3 | change | 6 | |
/// | 4 | change | 7 | |
/// | 5 | change | | 6 |
/// | 6 | context | 8 | 7 |
/// | 7 | context | 9 | 8 |
/// | 8 | collapsed | 10 | 9 |
/// | 9 | header, b.swift | | |
/// | 10–12 | change | | 1–3 |
@MainActor
@Suite struct UnifiedLayoutTests {
  /// Each test's windows, kept open until it ends.
  let openWindows = OpenWindows()

  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  final class RecordingView: DiffModelView {
    var replaced = 0
    func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) { replaced += 1 }
    func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) {}
    func modelDidLoadText(fileIndex: Int) {}
    func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {}
    func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) {}
    func modelDidChangeAttachments() {}
    func modelRequestsFocus() {}
    func modelDidChangeSearch() {}
    func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) {}
  }

  func makeModel(_ document: DiffDocument = Fixture.document) -> (DiffViewModel, RecordingView) {
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in Fixture.content(for: request.file.side(request.side)!.blob!)! })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
    let view = RecordingView()
    model.view = view
    return (model, view)
  }

  @Test func switchingKeepsTheCursorAndSelectionOnTheirLines() {
    let (model, view) = makeModel()
    var changed = 0
    model.documentChangedOnScreen = { changed += 1 }
    // New lines 6 and 7: rows 3 and 5 side by side.
    model.select(.lines(side: .new, from: 3, to: 5))
    #expect(model.cursor == DiffCursor(row: 5, side: .new))

    model.setLayout(.unified)
    #expect(model.isUnified)
    #expect(model.document.generation == 1)
    #expect(model.cursor == DiffCursor(row: 6, side: .new))
    #expect(model.selection?.side == .new && model.selection?.rows == 5...6)
    #expect(view.replaced == 1)
    #expect(changed == 1)

    model.setLayout(.sideBySide)
    #expect(model.cursor == DiffCursor(row: 5, side: .new))
    #expect(model.selection?.rows == 3...5)
    model.setLayout(.sideBySide)
    #expect(changed == 2)
  }

  @Test func theCursorVisitsEveryLineAndTakesItsSide() {
    let (model, _) = makeModel(Fixture.document.laidOut(.unified).document)
    model.click(row: 2, side: .new)
    var visited: [DiffCursor] = []
    for _ in 0..<5 {
      model.moveCursor(.down)
      visited.append(model.cursor!)
    }
    #expect(
      visited == [
        DiffCursor(row: 3, side: .old), DiffCursor(row: 4, side: .old), DiffCursor(row: 5, side: .new),
        DiffCursor(row: 6, side: .new), DiffCursor(row: 7, side: .new),
      ])
  }

  /// An unchanged line shows only its new side, so the cursor there is always on the new side, wherever it
  /// came from, and a range or comment started there uses it.
  @Test func anUnchangedLineAlwaysTakesTheNewSide() {
    let (model, _) = makeModel(Fixture.document.laidOut(.unified).document)
    model.click(row: 4, side: .old)
    model.moveCursor(.down)
    model.moveCursor(.down)
    #expect(model.cursor == DiffCursor(row: 6, side: .new))
    model.click(row: 7, side: .old)
    #expect(model.cursor == DiffCursor(row: 7, side: .new))
    // `h` on an unchanged line does nothing.
    model.switchSide(to: .old)
    #expect(model.cursor == DiffCursor(row: 7, side: .new))
    // From a removed line, `l` reaches the added line.
    model.click(row: 3, side: .old)
    model.switchSide(to: .new)
    #expect(model.cursor?.side == .new)
    #expect(model.document.rows[model.cursor!.row].newLine != nil)
    model.click(row: 2, side: .old)
    model.toggleLineRange()
    #expect(model.selection?.side == .new)
  }

  @Test func aChangeStartsAtItsFirstLine() {
    let (model, _) = makeModel(Fixture.document.laidOut(.unified).document)
    model.click(row: 2, side: .new)
    model.nextChange()
    #expect(model.cursor == DiffCursor(row: 3, side: .old))
    model.nextChange()
    #expect(model.cursor == DiffCursor(row: 10, side: .new))
  }

  @Test func aRangeKeepsTheSideItStartedOn() {
    let (model, _) = makeModel(Fixture.document.laidOut(.unified).document)
    model.click(row: 2, side: .new)
    model.moveCursor(.down, extending: true)
    model.moveCursor(.down, extending: true)
    model.moveCursor(.down, extending: true)
    #expect(model.cursor == DiffCursor(row: 5, side: .new))
    #expect(model.selection?.side == .new)
    #expect(model.selection?.rows == 2...5)
  }

  @Test func copyingARangeSkipsTheOtherSidesLines() async {
    let (model, _) = makeModel(Fixture.document.laidOut(.unified).document)
    // Rows 2 to 6 on the new side: rows 3 and 4 are removed lines, which the range does not cover.
    model.select(.lines(side: .new, from: 2, to: 6))
    #expect(await model.selectedText() == "new 5\nnew 6\nnew 7\n")
  }

  @Test func aReloadKeepsTheLayout() {
    let (model, _) = makeModel()
    model.setLayout(.unified)
    var reloaded = Fixture.document
    reloaded.generation = 5
    reloaded.nextRowID = RowID(1_000)
    model.replaceDocument(reloaded)
    #expect(model.isUnified)
    #expect(model.document.rows[3].oldLine == 6 && model.document.rows[3].newLine == nil)
  }

  @Test func wordChangesFollowTheirLinesUnified() async {
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in ContextExpansionTests.document },
        content: { _, request in request.side == .old ? ContextExpansionTests.old : ContextExpansionTests.new })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: ContextExpansionTests.document, repository: repository)
    }
    model.setLayout(.unified)
    model.viewportChanged(visibleRows: 0..<model.document.rows.count, readingFile: 0, byUser: true)
    await model.settle()
    let rows = model.document.rows
    #expect(rows[5].oldLine == 50 && rows[6].newLine == 50)
    #expect(model.wordChanges(rows[5], side: .old) == [14..<16])
    #expect(model.wordChanges(rows[6], side: .new) == [14..<17])
  }

  // MARK: View

  func makeView() -> (DiffViewModel, DiffScrollView) {
    let (model, _) = makeModel()
    model.setLayout(.unified)
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    openWindows.keep(window)
    return (model, scrollView)
  }

  @Test func eachRowDrawsOneSideAcrossTheWidthWithBothNumbers() async {
    let (model, scrollView) = makeView()
    let view = scrollView.diffView
    await model.settle()
    #expect(view.columns.unified)
    #expect(view.columns.text(.old) == view.columns.text(.new))
    #expect(view.columns.gutterWidth == view.columns.numberWidth * 2 + view.columns.markWidth)

    let removed = view.content(forRow: 3)
    #expect(removed.old?.line == 6 && removed.new == nil)
    #expect(removed.unified == DiffRenderer.UnifiedNumbers(old: 6, new: nil))
    let context = view.content(forRow: 6)
    #expect(context.old == nil && context.new?.line == 7)
    #expect(context.unified == DiffRenderer.UnifiedNumbers(old: 8, new: 7))
    // The row view draws only that side: its other side is neither text nor filler.
    #expect(view.rowView(forRow: 3)?.drawnTextKey(.old) != nil)
    #expect(view.rowView(forRow: 3)?.drawnTextKey(.new) == nil)
  }

  @Test func theGutterColumnUnderAPointPicksTheSide() {
    let (model, scrollView) = makeView()
    let view = scrollView.diffView
    let y = view.layout.top(of: 6) + 2
    #expect(view.position(at: CGPoint(x: 4, y: y))?.side == .old)
    #expect(view.position(at: CGPoint(x: view.columns.numberWidth + 4, y: y))?.side == .new)
    #expect(view.position(at: CGPoint(x: view.columns.gutterWidth + 40, y: y))?.side == .new)
    // A change row has one side, wherever the point is.
    #expect(view.position(at: CGPoint(x: view.columns.numberWidth + 4, y: view.layout.top(of: 3) + 2))?.side == .old)
    #expect(view.isInGutter(CGPoint(x: view.columns.gutterWidth - 1, y: y), side: .old))
    #expect(!view.isInGutter(CGPoint(x: view.columns.gutterWidth + 1, y: y), side: .new))
    _ = model
  }

  @Test func voiceOverReadsOneElementPerLine() {
    let (_, scrollView) = makeView()
    let view = scrollView.diffView
    let elements = view.accessibility.children().compactMap { $0 as? DiffCellElement }
    let rows = elements.map(\.row)
    #expect(rows.count == Set(rows).count)
    #expect(elements.first { $0.row == 6 }?.key.side == .new)
    #expect(elements.first { $0.row == 3 }?.key.side == .old)
  }
}

import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// Showing collapsed unchanged lines, and word-level highlights, in the model and the view.
@MainActor
@Suite struct ContextExpansionTests {
  /// Each test's windows, kept open until it ends.
  let openWindows = OpenWindows()

  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  nonisolated static let old = FileContent(
    id: ObjectID(String(repeating: "5", count: 40)),
    utf8: Array((1...100).map { "let value\($0) = \($0)\n" }.joined().utf8))
  /// Line 50 changes from `= 50` to `= 500`.
  nonisolated static let new = FileContent(
    id: ObjectID(String(repeating: "6", count: 40)),
    utf8: Array((1...100).map { $0 == 50 ? "let value50 = 500\n" : "let value\($0) = \($0)\n" }.joined().utf8))

  /// One 100-line file whose line 50 changed: regions 1–46 and 54–100 are collapsed.
  nonisolated static var document: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .modified,
      old: FileSide(path: "a.swift", mode: .regular, blob: old.id, lineCount: 100),
      new: FileSide(path: "a.swift", mode: .regular, blob: new.id, lineCount: 100),
      hunks: [
        .init(
          oldStart: 47, oldCount: 7, newStart: 47, newCount: 7,
          lines: [.context, .context, .context, .removed, .added, .context, .context, .context])
      ])
    return builder.build()
  }

  /// Row indices in ``document``.
  static let firstRegion = 1
  static let changedRow = 5
  static let lastRegion = 9

  final class RecordingView: DiffModelView {
    var revealed = 0
    var replaced = 0
    var reveals: [DiffViewModel.Reveal] = []
    func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) { replaced += 1 }
    func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) { revealed += 1 }
    func modelDidLoadText(fileIndex: Int) {}
    func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {}
    func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) { reveals.append(reveal) }
    func modelDidChangeAttachments() {}
    func modelRequestsFocus() {}
    func modelDidChangeSearch() {}
    func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) {}
  }

  func dependencies(_ values: inout DependencyValues) {
    values.diff = DiffClient(
      document: { _, _, _ in Self.document },
      content: { _, request in request.side == .old ? Self.old : Self.new })
    values.highlighter = .preview
  }

  func makeModel() -> (DiffViewModel, RecordingView) {
    let model = withDependencies(dependencies) { DiffViewModel(document: Self.document, repository: repository) }
    let view = RecordingView()
    model.view = view
    return (model, view)
  }

  // MARK: Model

  @Test func aLongRegionOffersStepsAndAShortOneOnlyAll() {
    let (model, _) = makeModel()
    #expect(model.expansions(forCollapsedRow: Self.firstRegion) == [.all, .first(20), .last(20)])
    #expect(model.expansions(forCollapsedRow: Self.changedRow) == [])
    let (shorter, _) = withDependencies(dependencies) {
      (DiffViewModel(document: Self.document.revealing([0: [1..<25]]), repository: repository), ())
    }
    // Lines 25–46 are 22 lines, too few for a step that leaves at least four hidden.
    #expect(shorter.expansions(forCollapsedRow: 25) == [.all])
  }

  @Test func showingTheFirstLinesKeepsTheCursorOnWhatIsLeft() {
    let (model, view) = makeModel()
    model.click(row: Self.firstRegion, side: .old)
    #expect(model.expandAtCursor(.first(20)))

    let rows = model.document.rows
    #expect(rows[1].kind == .context && rows[1].oldLine == 1)
    #expect(rows[21].kind == .collapsed && rows[21].oldLine == 21)
    #expect(model.cursor == DiffCursor(row: 21, side: .old))
    #expect(model.document.generation == 1)
    #expect(view.revealed == 1)
    #expect(view.reveals == [.row(21)])
    // The change below moved down with its rows.
    #expect(model.canGoToNextChange)
    model.nextChange()
    #expect(model.document.rows[model.cursor!.row].oldLine == 50)
  }

  @Test func showingTheLastLinesAndThenAllMovesTheCursorToTheFirstLineShown() {
    let (model, _) = makeModel()
    model.click(row: Self.firstRegion, side: .new)
    model.expandAtCursor(.last(20))
    #expect(model.document.rows[1].kind == .collapsed)
    #expect(model.document.hiddenLines(collapsedRow: 1).old == 1...26)
    #expect(model.document.rows[2].oldLine == 27)
    #expect(model.cursor == DiffCursor(row: 1, side: .new))

    model.expandAtCursor(.all)
    #expect(model.document.rows[1].kind == .context && model.document.rows[1].oldLine == 1)
    #expect(model.cursor == DiffCursor(row: 1, side: .new))
    #expect(!model.document.rows.contains { $0.kind == .collapsed && $0.oldLine == 1 })
    #expect(!model.expandAtCursor(.all))
  }

  @Test func aStepThatWouldLeaveTooFewLinesShowsThemAll() {
    let (model, _) = makeModel()
    // Region 54–100 is 47 lines. Showing the first 45 would leave 2.
    model.expand(collapsedRow: Self.lastRegion, .first(45))
    #expect(!model.document.rows.contains { $0.kind == .collapsed && ($0.oldLine ?? 0) > 50 })
    #expect(model.document.rows.last?.oldLine == 100)
  }

  @Test func theCursorAndSelectionFollowTheirRowsWhenLinesAppearAbove() {
    let (model, view) = makeModel()
    model.select(.lines(side: .new, from: Self.changedRow, to: Self.changedRow + 1))
    let cursor = model.cursor
    model.expand(collapsedRow: Self.firstRegion, .all)

    #expect(model.cursor == cursor.map { DiffCursor(row: $0.row + 45, side: $0.side) })
    #expect(model.selection?.rows == (Self.changedRow + 45)...(Self.changedRow + 46))
    // A cursor elsewhere is not scrolled to.
    #expect(view.reveals.isEmpty)
  }

  @Test func revealedLinesSurviveAReload() {
    let (model, _) = makeModel()
    model.expand(collapsedRow: Self.firstRegion, .first(20))
    var reloaded = Self.document
    reloaded.generation = 5
    reloaded.nextRowID = RowID(1_000)
    model.replaceDocument(reloaded)
    #expect(model.document.revealedLines == [0: [1..<21]])
    #expect(model.document.rows[20].kind == .context && model.document.rows[21].kind == .collapsed)
  }

  // MARK: Word changes

  @Test func wordChangesArriveWithTheText() async {
    let (model, _) = makeModel()
    let row = Self.document.rows[Self.changedRow]
    #expect(model.wordChanges(row, side: .old) == [])

    model.viewportChanged(visibleRows: 0..<Self.document.rows.count, readingFile: 0, byUser: true)
    await model.settle()

    // "let value50 = 50" against "let value50 = 500".
    #expect(model.wordChanges(row, side: .old) == [14..<16])
    #expect(model.wordChanges(row, side: .new) == [14..<17])
    // Context rows have none.
    #expect(model.wordChanges(Self.document.rows[4], side: .new) == [])
  }

  // MARK: View

  func makeView() -> (DiffViewModel, DiffScrollView, NSWindow) {
    let model = withDependencies(dependencies) { DiffViewModel(document: Self.document, repository: repository) }
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    openWindows.keep(window)
    return (model, scrollView, window)
  }

  func click(_ view: DiffDocumentView, at point: CGPoint, in window: NSWindow) {
    let location = view.convert(point, to: nil)
    let event = NSEvent.mouseEvent(
      with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    view.mouseDown(with: event)
  }

  @Test func aCollapsedRowDrawsItsButtonsAndAClickOnOneShowsItsLines() {
    let (model, scrollView, window) = makeView()
    let view = scrollView.diffView
    let content = view.content(forRow: Self.lastRegion)
    #expect(content.buttons == [.expand(.all), .expand(.first(20)), .expand(.last(20))])

    let layout = view.renderer.collapsedLayout(
      label: view.collapsedLabel(Self.lastRegion), buttons: content.buttons,
      height: view.layout.height(of: Self.lastRegion))
    let button = layout.buttons.first { $0.button == .expand(.last(20)) }!.frame
    let point = CGPoint(
      x: view.columns.gutterWidth + view.metrics.textInset + button.midX, y: view.layout.top(of: Self.lastRegion) + button.midY)
    #expect(view.collapsedButton(at: point, row: Self.lastRegion) == .last(20))
    click(view, at: point, in: window)

    #expect(model.document.hiddenLines(collapsedRow: Self.lastRegion).old == 54...80)
    #expect(model.document.rows.last?.oldLine == 100)
    #expect(model.cursor?.row == Self.lastRegion)
  }

  @Test func aClickBesideTheButtonsShowsEverything() {
    let (model, scrollView, window) = makeView()
    let view = scrollView.diffView
    click(view, at: CGPoint(x: view.bounds.width - 20, y: view.layout.top(of: Self.firstRegion) + 4), in: window)
    #expect(model.document.rows[1].oldLine == 1 && model.document.rows[1].kind == .context)
    #expect(model.cursor == DiffCursor(row: 1, side: .new))
  }

  @Test func returnShowsTheLinesUnderTheCursorAndKeepsTheTopRowInPlace() {
    let (model, scrollView, _) = makeView()
    let view = scrollView.diffView
    model.click(row: Self.lastRegion, side: .new)
    let changeTop = view.layout.top(of: Self.changedRow) - scrollView.visibleTop

    view.insertNewline(nil)

    #expect(model.document.rows.last?.oldLine == 100)
    #expect(view.layout.top(of: Self.changedRow) - scrollView.visibleTop == changeTop)
    #expect(view.layout.rowCount == model.document.rows.count)
  }

  @Test func voiceOverOffersTheButtonsAsActions() throws {
    let (model, scrollView, _) = makeView()
    let view = scrollView.diffView
    let elements = view.accessibility.children().compactMap { $0 as? DiffCellElement }
    let collapsed = try #require(elements.first { $0.row == Self.firstRegion })
    #expect(collapsed.accessibilityCustomActions()?.map(\.name) == [
      "Show All Hidden Lines", "Show First 20 Hidden Lines", "Show Last 20 Hidden Lines",
    ])
    #expect(elements.first { $0.row == Self.changedRow }?.accessibilityCustomActions() == nil)

    #expect(collapsed.showHiddenLines(.last(20)))
    #expect(model.document.hiddenLines(collapsedRow: Self.firstRegion).old == 1...26)
    #expect(model.cursor?.row == Self.firstRegion)
  }

    @Test func wordChangesAreDrawnAsMarks() async {
    let (model, scrollView, _) = makeView()
    let view = scrollView.diffView
    await model.settle()
    let marks = view.content(forRow: Self.changedRow).old?.text.marks
    #expect(marks == [DiffRenderer.TextMark(range: 14..<16, style: .removedWord)])
    #expect(view.rowView(forRow: Self.changedRow)?.drawnTextKey(.new)?.marks == [DiffRenderer.TextMark(range: 14..<17, style: .addedWord)])
  }
}

import AppKit
import ConcurrencyExtras
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// One search across the whole diff (see docs/ux.md, "Search").
///
/// The fixture's a.swift has old lines "old N" and new lines "new N"; b.swift is "let b = 1", "let c = 2",
/// "let d = 3". Rows: 2 context (5, 5), 3 change (6, 6), 4 change (7, -), 5 context (8, 7), 6 context (9, 8),
/// 9–11 added lines of b.swift.
@MainActor
@Suite struct SearchTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  final class RecordingView: DiffModelView {
    var searchChanges = 0
    var reveals: [DiffViewModel.Reveal] = []
    func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) {}
    func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) {}
    func modelDidLoadText(fileIndex: Int) {}
    func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {}
    func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) { reveals.append(reveal) }
    func modelDidChangeAttachments() {}
    func modelRequestsFocus() {}
    func modelDidChangeSearch() { searchChanges += 1 }
  }

  nonisolated static func load(_ file: DiffFile, _ side: DiffSide) async -> FileContent? {
    file.side(side)?.blob.flatMap(Fixture.content(for:))
  }

  // MARK: The search itself

  @Test func searchesEveryLineTheDiffShowsOnce() async {
    let result = await DiffSearch.search("new", in: Fixture.document, loaded: [:], load: Self.load)
    // Context rows 2, 5, and 6 once each, on their new side; the change row's new side; none in b.swift.
    #expect(result.matches.map(\.row) == [2, 3, 5, 6])
    #expect(result.matches.allSatisfy { $0.side == .new && $0.range == 0..<3 })
    #expect(!result.isTruncated)
  }

  @Test func searchesBothSidesOfAChangeIgnoringCase() async {
    let result = await DiffSearch.search("OLD 7", in: Fixture.document, loaded: [:], load: Self.load)
    #expect(result.matches == [SearchMatch(row: 4, side: .old, range: 0..<5)])
    let both = await DiffSearch.search(" 6", in: Fixture.document, loaded: [:], load: Self.load)
    #expect(both.matches == [SearchMatch(row: 3, side: .old, range: 3..<5), SearchMatch(row: 3, side: .new, range: 3..<5)])
  }

  @Test func linesInCollapsedRowsAreNotSearched() async {
    // Old line 2 and new line 15 are hidden in collapsed rows.
    #expect(await DiffSearch.search("old 2", in: Fixture.document, loaded: [:], load: Self.load).matches.isEmpty)
    #expect(await DiffSearch.search("new 15", in: Fixture.document, loaded: [:], load: Self.load).matches.isEmpty)
  }

  @Test func everyMatchInALineInUTF16() async {
    let content = FileContent(id: ObjectID(String(repeating: "7", count: 40)), utf8: Array("🎉ab ab AB\n".utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "e.txt", mode: .regular, blob: content.id, lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    let result = await DiffSearch.search("ab", in: builder.build(), loaded: [content.id: content]) { _, _ in nil }
    #expect(result.matches.map(\.range) == [2..<4, 5..<7, 8..<10])
  }

  @Test func aSearchStopsAtItsLimit() async {
    let result = await DiffSearch.search("e", in: Fixture.document, loaded: [:], limit: 3, load: Self.load)
    #expect(result.matches.count == 3)
    #expect(result.isTruncated)
  }

  @Test func aSideThatCannotLoadIsSkipped() async {
    let result = await DiffSearch.search("let", in: Fixture.document, loaded: [:]) { _, _ in nil }
    #expect(result.matches.isEmpty)
  }

  // MARK: The model

  func makeModel(clock: TestClock<Duration>) -> (DiffViewModel, RecordingView) {
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in Fixture.content(for: request.file.side(request.side)!.blob!)! })
      $0.highlighter = .preview
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    let view = RecordingView()
    model.view = view
    return (model, view)
  }

  /// Waits until the model's search is done. The clock is a test clock, so nothing here waits on time.
  func finish(_ model: DiffViewModel, _ clock: TestClock<Duration>) async {
    await clock.advance(by: DiffViewModel.searchDelay)
    await model.searchTask?.value
  }

  @Test func typingSearchesAfterAPauseAndGoesToTheFirstMatch() async {
    let clock = TestClock()
    let (model, view) = makeModel(clock: clock)
    model.click(row: 4, side: .old)
    model.search("new")
    #expect(model.isSearching)
    #expect(model.searchMatches.isEmpty)
    await finish(model, clock)

    #expect(model.searchMatches.count == 4)
    #expect(model.matchCountsByFile == [0: 4])
    // The first match at or after the cursor's row.
    #expect(model.currentMatch == 2)
    #expect(model.cursor == DiffCursor(row: 5, side: .new))
    #expect(model.searchStatus == "3 of 4")
    #expect(view.searchChanges > 0)
    #expect(view.reveals.last == .row(5))
  }

  @Test func stepsThroughMatchesAndWraps() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    #expect(model.currentMatch == 0)
    model.nextMatch()
    model.nextMatch()
    model.nextMatch()
    #expect(model.currentMatch == 3)
    model.nextMatch()
    #expect(model.currentMatch == 0)
    model.previousMatch()
    #expect(model.currentMatch == 3)
    #expect(model.cursor == DiffCursor(row: 6, side: .new))
  }

  @Test func aContextMatchIsMarkedOnBothSidesAndTheCurrentOneDiffers() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new 5")
    await finish(model, clock)
    #expect(model.searchMarks(row: 2, side: .old) == [DiffRenderer.TextMark(range: 0..<5, style: .currentMatch)])
    #expect(model.searchMarks(row: 2, side: .new) == [DiffRenderer.TextMark(range: 0..<5, style: .currentMatch)])
    model.search("new")
    await finish(model, clock)
    model.nextMatch()
    #expect(model.searchMarks(row: 2, side: .new) == [DiffRenderer.TextMark(range: 0..<3, style: .match)])
    // A change row's match is on its own side only.
    #expect(model.searchMarks(row: 3, side: .old) == [])
  }

  @Test func aNewDocumentIsSearchedAgainKeepingTheCurrentMatch() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    model.nextMatch()
    model.nextMatch()
    #expect(model.currentMatch == 2)
    // Showing the hidden lines above moves every row down, and adds no matches, since they say "old".
    model.expand(collapsedRow: 1, .all)
    await model.searchTask?.value
    #expect(model.searchMatches.count == 4 + 4)
    #expect(model.searchMatches[model.currentMatch!].row == 5 + 3)
  }

  @Test func anEmptyQueryEndsTheSearch() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    model.endSearch()
    #expect(model.searchMatches.isEmpty && model.currentMatch == nil)
    #expect(model.searchStatus == "")
    #expect(model.searchMarks(row: 2, side: .new) == [])
    model.search("zzz")
    await finish(model, clock)
    #expect(model.searchStatus == "No matches")
    #expect(!model.canStepThroughMatches)
  }

  @Test func keysInTheDiff() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    let scrollView = DiffScrollView(model: model)
    let view = scrollView.diffView
    var requested = 0
    model.searchRequested = { requested += 1 }
    view.insertText("/")
    #expect(requested == 1)
    model.search("new")
    await finish(model, clock)
    let first = model.currentMatch
    view.insertText("n")
    #expect(model.currentMatch == first.map { $0 + 1 })
    view.insertText("N")
    #expect(model.currentMatch == first)
  }
}

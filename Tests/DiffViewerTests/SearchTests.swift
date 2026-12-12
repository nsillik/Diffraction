import AppKit
import ConcurrencyExtras
import Dependencies
import Foundation
import Git
import Highlighting
import Synchronization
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
    func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) {}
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
    // Lines 1–4 and new lines 9–19 are hidden, and say "new" too.
    #expect(model.searchStatus == "3 of 4 in 1 file, 15 hidden")
    #expect(view.searchChanges > 0)
    // The match itself, which a wrapped line could hold far below the row's top.
    #expect(view.reveals.last == .text(row: 5, side: .new, offset: 0))
  }

  /// Matches on rows 2, 3, 5, and 6; collapsed rows 1 and 7 hide more, and are stops in row order.
  @Test func stepsThroughMatchesAndCollapsedRowsAndWraps() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    #expect(model.currentMatch == 0)
    model.nextMatch()
    model.nextMatch()
    model.nextMatch()
    #expect(model.currentMatch == 3)
    #expect(model.cursor == DiffCursor(row: 6, side: .new))
    model.nextMatch()
    #expect(model.currentMatch == nil)
    #expect(model.currentHiddenRow == 7)
    #expect(model.cursor?.row == 7)
    #expect(model.searchStatus == "11 hidden here, 4 matches in 1 file, 15 hidden in all")
    // Wraps to the first stop, the collapsed row above the first match.
    model.nextMatch()
    #expect(model.currentHiddenRow == 1)
    model.nextMatch()
    #expect(model.currentMatch == 0 && model.currentHiddenRow == nil)
    model.previousMatch()
    #expect(model.currentHiddenRow == 1)
    model.previousMatch()
    #expect(model.currentHiddenRow == 7)
    model.previousMatch()
    #expect(model.currentMatch == 3)
  }

  /// With only hidden matches, `n` and `N` stop on the collapsed rows, and showing one makes its first
  /// match current.
  @Test func hiddenOnlyMatchesAreStopsAndShowingOneGoesToItsMatch() async {
    let clock = TestClock()
    let (model, view) = makeModel(clock: clock)
    model.search("new 1")
    await finish(model, clock)
    #expect(model.canStepThroughMatches)
    #expect(model.hiddenMatchCountsByFile == [0: 11])
    model.nextMatch()
    #expect(model.currentHiddenRow == 1)
    #expect(model.searchStatus == "1 hidden here, 11 hidden in all")
    #expect(model.hiddenStopAnnouncement == "1 match in collapsed lines. Press Return to show them.")
    model.nextMatch()
    #expect(model.currentHiddenRow == 7)
    #expect(view.reveals.last == .row(7))
    model.nextMatch()
    #expect(model.currentHiddenRow == 1)
    model.previousMatch()
    #expect(model.currentHiddenRow == 7)

    #expect(model.expandAtCursor(.all))
    #expect(model.currentHiddenRow == nil)
    await model.searchTask?.value
    #expect(model.searchMatches.count == 10)
    #expect(model.currentMatch.map { model.document.rows[model.searchMatches[$0].row].newLine } == 10)
    #expect(model.searchStatus == "1 of 10 in 1 file, 1 hidden")
  }

  /// "No matches" waits for the hidden lines, so it is never said for text that is only hidden.
  @Test func noMatchesWaitsForTheHiddenLines() async {
    let clock = TestClock()
    let gate = SearchGate()
    let aLoads = LockIsolated(0)
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          // The shown pass loads a.swift's two sides; the hidden pass, which loads them again, waits.
          if request.file.path == "a.swift", aLoads.withValue({ $0 += 1; return $0 }) > 2 { await gate.wait() }
          return Fixture.content(for: request.file.side(request.side)!.blob!)!
        })
      $0.highlighter = .preview
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.search("new 1")
    await clock.advance(by: DiffViewModel.searchDelay)
    while model.isSearching { await Task.yield() }
    #expect(model.searchMatches.isEmpty && model.isCountingHidden)
    #expect(model.searchStatus == "Searching\u{2026}")
    gate.open()
    await model.searchTask?.value
    #expect(model.searchStatus == "No matches in shown lines, 11 hidden")
  }

  /// A refresh searches only the files whose text or rows changed, and the others keep their matches and
  /// hidden counts.
  @Test func aRefreshSearchesOnlyWhatChanged() async {
    let clock = TestClock()
    let loads = LockIsolated<[String]>([])
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          loads.withValue { $0.append(request.file.path) }
          return Fixture.content(for: request.file.side(request.side)!.blob!)!
        })
      $0.highlighter = .preview
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.search("e")
    await finish(model, clock)
    let matches = model.searchMatches
    let hidden = model.hiddenMatches
    #expect(model.matchCountsByFile.keys.sorted() == [0, 1])
    #expect(!hidden.isEmpty)

    // The same files again: nothing is searched.
    loads.setValue([])
    var same = Fixture.document
    same.generation = 1
    same.nextRowID = RowID(500)
    model.replaceDocument(same)
    #expect(model.searchTask == nil && !model.isSearching)
    #expect(model.searchMatches == matches)
    #expect(model.hiddenMatches == hidden)
    #expect(loads.value.isEmpty)

    // Lines shown in a.swift: only a.swift is searched again, and b.swift keeps its matches.
    let bMatches = model.matchCountsByFile[1]
    model.expand(collapsedRow: 7, .all)
    await model.searchTask?.value
    // Both sides for the shown lines, then the new side for the hidden ones.
    #expect(loads.value == ["a.swift", "a.swift", "a.swift"])
    #expect(model.matchCountsByFile[1] == bMatches)
    #expect(model.hiddenMatches.keys.allSatisfy { model.document.rows[$0].fileIndex == 0 })
    #expect(model.searchMatches.map(\.row) == model.searchMatches.map(\.row).sorted())
  }

  @Test func aRefreshWithDuplicatePathsCarriesMatchesOnlyOnce() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    let matches = model.searchMatches
    let hidden = model.hiddenMatches
    #expect(!matches.isEmpty && !hidden.isEmpty)

    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: 1)
    let file = Fixture.document.files[0]
    for _ in 0..<2 {
      builder.appendTextFile(
        status: .modified, old: file.old, new: file.new,
        hunks: [
          .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
        ])
    }
    model.replaceDocument(builder.build())
    #expect(model.searchMatches == matches)
    #expect(model.hiddenMatches == hidden)
    await model.searchTask?.value
    #expect(model.matchCountsByFile == [0: matches.count, 1: matches.count])
    #expect(model.hiddenMatches.count == 2 * hidden.count)

    model.replaceDocument(Fixture.document)
    await model.searchTask?.value
    #expect(model.searchMatches == matches)
    #expect(model.hiddenMatches == hidden)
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

  /// Every side the model's marks fall on reads the query, right after the document changes and before the
  /// new search lands.
  func marksAreOnMatchingText(_ model: DiffViewModel, _ query: String) -> Bool {
    for index in model.document.rows.indices {
      let row = model.document.rows[index]
      for side in DiffSide.allCases {
        for mark in model.searchMarks(row: index, side: side) {
          let shownSide = row.kind == .context ? DiffSide.new : side
          guard let line = row.line(on: shownSide), let blob = model.document.files[row.fileIndex].side(shownSide)?.blob,
            let text = Fixture.content(for: blob)?.line(line)
          else { return false }
          let units = Array(text.utf16)
          guard mark.range.upperBound <= units.count,
            String(decoding: units[mark.range], as: UTF16.self).lowercased() == query.lowercased()
          else { return false }
        }
      }
    }
    return true
  }

  /// The review of #31: after a reveal, old row indices drew marks on revealed "old" lines until the new
  /// search landed.
  @Test func matchesMoveWithTheirLinesBeforeTheNewSearchLands() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    model.nextMatch()
    let current = model.searchMatches[model.currentMatch!]
    let currentLine = model.document.rows[current.row].newLine

    model.expand(collapsedRow: 1, .all)
    // The new search has not run yet.
    #expect(model.isSearching)
    #expect(model.searchMatches.count == 4)
    #expect(marksAreOnMatchingText(model, "new"))
    #expect(model.document.rows[model.searchMatches[model.currentMatch!].row].newLine == currentLine)

    model.setLayout(.unified)
    #expect(marksAreOnMatchingText(model, "new"))
    #expect(model.matchCountsByFile == [0: 4])
    await model.searchTask?.value
    #expect(marksAreOnMatchingText(model, "new"))
    #expect(model.document.rows[model.searchMatches[model.currentMatch!].row].newLine == currentLine)
  }

  @Test func aSideWhoseTextChangedLosesItsMatchesUntilTheNewSearch() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    model.search("new")
    await finish(model, clock)
    // The same document, with a.swift's new side at another version.
    var changed = Fixture.document
    changed.generation = 1
    changed.nextRowID = RowID(500)
    changed.files[0].new?.blob = ObjectID(String(repeating: "8", count: 40))
    model.replaceDocument(changed)
    #expect(model.searchMatches.isEmpty)
    #expect(model.currentMatch == nil)
  }

  @Test func hiddenMatchesAreCountedOnTheirCollapsedRow() async {
    let clock = TestClock()
    let (model, _) = makeModel(clock: clock)
    // "new 1" is on new lines 1, and 10 to 19; lines 1 to 4 and 9 to 19 are hidden. None is shown.
    model.search("new 1")
    await finish(model, clock)
    #expect(model.searchMatches.isEmpty)
    #expect(model.hiddenMatches == [1: 1, 7: 10])
    #expect(model.searchStatus == "No matches in shown lines, 11 hidden")
    let scrollView = DiffScrollView(model: model)
    #expect(scrollView.diffView.collapsedLabel(7).hasSuffix("10 matches"))
    #expect(scrollView.diffView.collapsedLabel(1).hasSuffix("1 match"))
    // Showing the lines makes them matches.
    model.expand(collapsedRow: 7, .all)
    await model.searchTask?.value
    #expect(model.searchMatches.count == 10)
    #expect(model.searchStatus.hasSuffix("1 hidden"))
  }

  /// A search loads a few files ahead and lets each go once searched, rather than holding them all.
  @Test func aSearchLoadsAFewFilesAtATime() async {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    for index in 0..<40 {
      let blob = ObjectID(String(format: "%040x", index + 1))
      builder.appendTextFile(
        status: .added, old: nil, new: FileSide(path: "f\(index).txt", mode: .regular, blob: blob, lineCount: 1),
        hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    }
    let document = builder.build()
    let inFlight = LockIsolated(0)
    let mostInFlight = LockIsolated(0)
    let result = await DiffSearch.search("x", in: document, loaded: [:]) { file, _ in
      inFlight.withValue { $0 += 1 }
      mostInFlight.withValue { $0 = max($0, inFlight.value) }
      await Task.yield()
      inFlight.withValue { $0 -= 1 }
      return FileContent(id: file.new!.blob!, utf8: Array("x\n".utf8))
    }
    #expect(result.matches.count == 40)
    #expect(result.matches.map(\.row) == result.matches.map(\.row).sorted())
    #expect(mostInFlight.value <= DiffSearch.concurrentLoads)
  }
}

/// Holds loads until the test opens it.
final class SearchGate: Sendable {
  private let state = Mutex((isOpen: false, waiters: [CheckedContinuation<Void, Never>]()))

  func open() {
    let waiters = state.withLock { state in
      state.isOpen = true
      defer { state.waiters = [] }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let isOpen = state.withLock { state in
        if !state.isOpen { state.waiters.append(continuation) }
        return state.isOpen
      }
      if isOpen { continuation.resume() }
    }
  }
}

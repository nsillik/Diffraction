import ConcurrencyExtras
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

@MainActor
@Suite struct DiffViewModelTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// Records what the model asks of its view.
  final class RecordingView: DiffModelView {
    var reveals: [DiffViewModel.Reveal] = []
    var loadedFiles: [Int] = []
    var cursorMoves = 0
    var replaced = 0
    /// Why lines could not take a comment, with the row and side asked about.
    var explanations: [(reason: String, row: Int, side: DiffSide)] = []

    func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) { replaced += 1 }
    func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) { replaced += 1 }
    func modelDidLoadText(fileIndex: Int) { loadedFiles.append(fileIndex) }
    func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {
      cursorMoves += 1
    }
    func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) { reveals.append(reveal) }
    func modelDidChangeAttachments() {}
    func modelRequestsFocus() {}
    func modelDidChangeSearch() {}
    func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) { explanations.append((reason, row, side)) }
  }

  /// A model with clients that serve the fixture and record what is asked of them.
  func makeModel(
    requests: LockIsolated<[String]> = LockIsolated([]),
    failing: Set<ObjectID> = []
  ) -> (DiffViewModel, RecordingView) {
    let view = RecordingView()
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          let blob = request.file.side(request.side)!.blob!
          requests.withValue { $0.append("\(request.file.path) \(request.side)") }
          if failing.contains(blob) { throw DiffClientError.noContent(path: request.file.path, side: request.side) }
          return Fixture.content(for: blob)!
        })
      $0.highlighter = HighlightClient(
        language: { path, _ in path.hasSuffix(".swift") ? LanguageID("swift") : nil },
        highlight: { batch in
          AsyncStream { continuation in
            for request in batch {
              let lines = (0..<request.content.lineCount).map { _ in [StyleRun(start: 0, length: 3, style: .keyword)] }
              continuation.yield(HighlightResult(key: request.key, text: HighlightedText(lines: lines), outcome: .highlighted))
            }
            continuation.finish()
          }
        })
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.view = view
    return (model, view)
  }

  @Test func loadsTheVisibleFileFirstThenItsNeighbours() async {
    let requests = LockIsolated<[String]>([])
    let (model, view) = makeModel(requests: requests)
    model.maximumConcurrentLoads = 1

    model.viewportChanged(visibleRows: 9..<12, readingFile: 1, byUser: true)
    await model.settle()

    #expect(requests.value == ["b.swift new", "a.swift old", "a.swift new"])
    #expect(model.text(file: 1, side: .new).content == Fixture.newB)
    #expect(model.text(file: 1, side: .new).highlight != nil)
    #expect(model.lineText(Fixture.document.rows[9], side: .new) == "let b = 1")
    // Text, then colours, for each side.
    #expect(Set(view.loadedFiles) == [0, 1])
  }

  @Test func filesBeyondThePrefetchMarginWait() async {
    let requests = LockIsolated<[String]>([])
    let (model, _) = makeModel(requests: requests)
    model.prefetchScreens = 0

    model.viewportChanged(visibleRows: 2..<4, readingFile: 0, byUser: true)
    await model.settle()

    #expect(requests.value.sorted() == ["a.swift new", "a.swift old"])
    #expect(model.text(file: 1, side: .new).content == nil)
  }

  @Test func filesWithoutTextAreNeverRequested() async {
    let requests = LockIsolated<[String]>([])
    let (model, _) = makeModel(requests: requests)

    model.viewportChanged(visibleRows: 12..<14, readingFile: 2, byUser: true)
    await model.settle()

    #expect(!requests.value.contains { $0.hasPrefix("c.png") })
  }

  @Test func aFailedLoadIsMarkedAndNotRetried() async {
    let requests = LockIsolated<[String]>([])
    let (model, _) = makeModel(requests: requests, failing: [Fixture.newB.id])

    model.viewportChanged(visibleRows: 9..<12, readingFile: 1, byUser: true)
    await model.settle()
    model.viewportChanged(visibleRows: 9..<12, readingFile: 1, byUser: true)
    await model.settle()

    #expect(model.text(file: 1, side: .new).failed)
    #expect(requests.value.filter { $0 == "b.swift new" }.count == 1)
  }

  @Test func theFirstKeyStartsAtTheTopOfTheViewport() {
    let (model, view) = makeModel()
    model.viewportChanged(visibleRows: 5..<12, readingFile: 0, byUser: true)

    model.moveCursor(.down)

    #expect(model.cursor == DiffCursor(row: 5, side: .new))
    #expect(view.reveals == [.row(5)])
  }

  @Test func aCursorScrolledOutOfViewRestartsFromTheViewport() {
    let (model, _) = makeModel()
    model.viewportChanged(visibleRows: 1..<8, readingFile: 0, byUser: true)
    model.moveCursor(.down)
    #expect(model.cursor == DiffCursor(row: 1, side: .new))

    model.viewportChanged(visibleRows: 9..<14, readingFile: 1, byUser: true)
    model.moveCursor(.up)

    #expect(model.cursor == DiffCursor(row: 13, side: .new))
  }

  @Test func shiftAndVExtendAWholeLineRange() {
    let (model, _) = makeModel()
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    model.click(row: 2, side: .old)

    model.moveCursor(.down, extending: true)
    model.moveCursor(.down, extending: true)
    #expect(model.selection == .lines(side: .old, from: 2, to: 4))

    model.moveCursor(.down)
    #expect(model.selection == nil)

    model.toggleLineRange()
    model.moveCursor(.down)
    #expect(model.selection == .lines(side: .old, from: 5, to: 6))
    #expect(model.isExtendingLines)

    model.cancelSelection()
    #expect(model.selection == nil)
    #expect(!model.isExtendingLines)
    #expect(model.cursor == DiffCursor(row: 6, side: .old))
  }

  @Test func switchingSidesEndsARange() {
    let (model, _) = makeModel()
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    model.click(row: 3, side: .old)
    model.toggleLineRange()

    model.switchSide(to: .new)

    #expect(model.cursor == DiffCursor(row: 3, side: .new))
    #expect(model.selection == nil)
    #expect(!model.isExtendingLines)
  }

  @Test func aClickOnFillerKeepsTheCursor() {
    let (model, _) = makeModel()
    model.click(row: 3, side: .new)

    model.click(row: 4, side: .new)

    #expect(model.cursor == DiffCursor(row: 3, side: .new))
  }

  @Test func aMouseSelectionMovesTheCursorToItsEnd() {
    let (model, _) = makeModel()

    model.select(
      DiffSelection(
        side: .old, anchor: TextPosition(row: 2, offset: 1), head: TextPosition(row: 5, offset: 2), granularity: .character))

    #expect(model.cursor == DiffCursor(row: 5, side: .old))
    #expect(model.hasSelection)
  }

  @Test func nextAndPreviousChangeMoveAndReveal() {
    let (model, view) = makeModel()
    model.viewportChanged(visibleRows: 0..<6, readingFile: 0, byUser: true)
    #expect(model.canGoToNextChange)

    model.nextChange()
    #expect(model.cursor == DiffCursor(row: 3, side: .new))
    model.nextChange()
    #expect(model.cursor == DiffCursor(row: 9, side: .new))
    model.previousChange()
    #expect(model.cursor == DiffCursor(row: 3, side: .new))
    #expect(!model.canGoToPreviousChange)
    #expect(view.reveals == [.row(3), .row(9), .row(3)])
  }

  @Test func choosingAFileHoldsTheSelectionUntilTheReaderScrolls() {
    let (model, view) = makeModel()

    model.fileSelected(2)
    #expect(model.currentFileIndex == 2)
    #expect(model.cursor == DiffCursor(row: 13, side: .new))
    #expect(view.reveals.last == .fileHeader(2))

    // The last file cannot reach the top, so the view reports the file above it.
    model.viewportChanged(visibleRows: 9..<14, readingFile: 1, byUser: false)
    #expect(model.currentFileIndex == 2)

    // Once the reader scrolls, the cursor, still on screen, decides.
    model.viewportChanged(visibleRows: 8..<14, readingFile: 1, byUser: true)
    #expect(model.currentFileIndex == 2)
    // With the cursor scrolled away, the reading line does.
    model.viewportChanged(visibleRows: 2..<8, readingFile: 0, byUser: true)
    #expect(model.currentFileIndex == 0)
  }

  @Test func nextAndPreviousFile() {
    let (model, view) = makeModel()
    model.click(row: 5, side: .old)

    model.nextFile()
    #expect(model.cursor == DiffCursor(row: 9, side: .new))
    #expect(model.currentFileIndex == 1)
    model.previousFile()
    #expect(model.cursor == DiffCursor(row: 1, side: .new))
    #expect(model.currentFileIndex == 0)
    #expect(view.reveals == [.fileHeader(1), .fileHeader(0)])
  }

  @Test func copyLoadsTextThatHasNotArrived() async {
    let (model, _) = makeModel()
    model.select(.lines(side: .new, from: 6, to: 11))

    let text = await model.selectedText()

    #expect(text == "new 8\nlet b = 1\nlet c = 2\nlet d = 3\n")
  }

  /// The fixture with a new two-line file in front, so every row moves down three.
  static func fixtureWithFileInFront() -> DiffDocument {
    let previous = Fixture.document
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: 1, firstRowID: previous.nextRowID)
    builder.appendTextFile(
      status: .added, old: nil,
      new: FileSide(path: "0.swift", mode: .regular, blob: ObjectID(String(repeating: "4", count: 40)), lineCount: 2),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    let a = previous.files[0]
    builder.appendTextFile(
      status: a.status, old: a.old, new: a.new,
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    return builder.build()
  }

  @Test func aReloadKeepsTheCursorAndSelectionOnTheirLines() {
    let (model, view) = makeModel()
    model.select(.lines(side: .old, from: 2, to: 5))

    model.replaceDocument(Self.fixtureWithFileInFront())

    #expect(model.cursor == DiffCursor(row: 8, side: .old))
    #expect(model.selection == .lines(side: .old, from: 5, to: 8))
    #expect(model.currentFileIndex == 1)
    #expect(view.replaced == 1)
  }

  @Test func aReloadDropsTheCursorWhenItsFileLeft() {
    let (model, _) = makeModel()
    model.click(row: 10, side: .new)

    model.replaceDocument(Self.fixtureWithFileInFront())

    #expect(model.cursor == nil)
  }

  @Test func aReloadReleasesTextNoFileUses() async {
    let (model, _) = makeModel()
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()
    #expect(model.cachedBlobCount == (3, 3))

    // b.swift is gone from the new document.
    model.replaceDocument(Self.fixtureWithFileInFront())

    #expect(model.cachedBlobCount == (2, 2))
    #expect(model.text(file: 1, side: .old).content == Fixture.oldA)
  }

  @Test func textAndColoursLoadOffTheMainThread() async {
    let threads = LockIsolated<Set<String>>([])
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          threads.withValue { _ = $0.insert("content main=\(Thread.isMainThread)") }
          return Fixture.content(for: request.file.side(request.side)!.blob!)!
        })
      $0.highlighter = HighlightClient(
        language: { _, _ in LanguageID("swift") },
        highlight: { batch in
          threads.withValue { _ = $0.insert("highlight main=\(Thread.isMainThread)") }
          return AsyncStream { continuation in
            for request in batch {
              continuation.yield(HighlightResult(key: request.key, text: .plain(lineCount: request.content.lineCount), outcome: .highlighted))
            }
            continuation.finish()
          }
        })
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }

    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()

    #expect(threads.value == ["content main=false", "highlight main=false"])
  }

  @Test func replacingTheDocumentKeepsLoadedText() async {
    let requests = LockIsolated<[String]>([])
    let (model, view) = makeModel(requests: requests)
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()
    model.click(row: 3, side: .old)

    model.replaceDocument(Fixture.document)
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()

    #expect(requests.value.count == 3)
    #expect(model.text(file: 0, side: .old).content == Fixture.oldA)
    #expect(model.cursor == DiffCursor(row: 3, side: .old))
    #expect(view.replaced == 1)
  }
}

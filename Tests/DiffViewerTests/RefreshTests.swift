import AppKit
import ConcurrencyExtras
import Dependencies
import Foundation
@testable import Git
import Highlighting
import Testing

@testable import DiffViewer

/// Live refresh in the model and the view. Documents and mappings are built by hand here; the Git module
/// tests how real mappings are made.
@MainActor
@Suite struct RefreshTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  static let addedFile = Fixture.content("4", lines: ["let first = 1", "let second = 2"])

  /// The fixture with a new two-line file in front, so every previous row moves down three rows.
  static func documentWithFileInFront(following previous: DiffDocument) -> DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: Fixture.comparison, generation: previous.generation + 1, firstRowID: previous.nextRowID)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "0.swift", mode: .regular, blob: addedFile.id, lineCount: 2),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    // The fixture's files, unchanged.
    let a = previous.files[0]
    builder.appendTextFile(
      status: a.status, old: a.old, new: a.new,
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    let b = previous.files[1]
    builder.appendTextFile(
      status: b.status, old: nil, new: b.new,
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, lines: [.added, .added, .added])])
    let c = previous.files[2]
    builder.appendFile(status: c.status, old: c.old, new: c.new, content: c.content)
    return builder.build()
  }

  static func mapping(from previous: DiffDocument, to current: DiffDocument, fates: [RowFate]) -> DocumentUpdate {
    let links = [FileLink?](repeating: nil, count: previous.files.count)
    return DocumentUpdate(
      document: current,
      mapping: RowMapping(
        fromGeneration: previous.generation, toGeneration: current.generation, fates: fates, oldLinks: links,
        newLinks: links))
  }

  /// Every previous row moved down three rows.
  static func shiftedUpdate(_ previous: DiffDocument) -> DocumentUpdate {
    let current = documentWithFileInFront(following: previous)
    return mapping(from: previous, to: current, fates: previous.rows.indices.map { .same($0 + 3) })
  }

  final class RecordingView: DiffModelView {
    var applied: [(from: Int, cursor: DiffCursor?)] = []
    var previousGeneration = 0
    func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) {
      applied.append((previousGeneration, previousCursor))
    }
    func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) {}
    func modelDidLoadText(fileIndex: Int) {}
    func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {}
    func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) {}
    func modelDidChangeAttachments() {}
    func modelRequestsFocus() {}
    func modelDidChangeSearch() {}
    func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) {}
  }

  func makeModel(document: DiffDocument = Fixture.document, requests: LockIsolated<[String]> = LockIsolated([]))
    -> DiffViewModel
  {
    let added = Self.addedFile
    return withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in document },
        content: { _, request in
          let blob = request.file.side(request.side)!.blob!
          requests.withValue { $0.append(request.file.path) }
          return blob == added.id ? added : Fixture.content(for: blob)!
        })
      $0.highlighter = .preview
      // The prefetch's limit never passes unless a test advances this clock.
      $0.continuousClock = TestClock()
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
  }

  @Test func aMappingFromAnotherDocumentIsRefused() {
    let model = makeModel()
    var update = Self.shiftedUpdate(Fixture.document)
    update.mapping.fromGeneration = 7

    #expect(!model.apply(update))
    #expect(model.document.generation == 0)
  }

  @Test func theCursorAndSelectionFollowTheirLines() {
    let model = makeModel()
    let view = RecordingView()
    model.view = view
    model.click(row: 5, side: .old)
    model.select(.lines(side: .new, from: 9, to: 10))

    #expect(model.apply(Self.shiftedUpdate(Fixture.document)))

    #expect(model.document.generation == 1)
    #expect(model.selection == .lines(side: .new, from: 12, to: 13))
    #expect(model.cursor == DiffCursor(row: 13, side: .new))
    #expect(view.applied.count == 1)
    #expect(view.applied.first?.cursor == DiffCursor(row: 10, side: .new))
  }

  @Test func aDeletedReadingLineHandsItsPlaceToTheNextSurvivingRow() {
    let model = makeModel()
    model.click(row: 5, side: .old)
    let current = Self.documentWithFileInFront(following: Fixture.document)
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0 + 3) }
    fates[5] = .gone(before: 7, after: 9)

    #expect(model.apply(Self.mapping(from: Fixture.document, to: current, fates: fates)))

    #expect(model.cursor == DiffCursor(row: 9, side: .old))
  }

  @Test func aSelectionWithNothingLeftIsCleared() {
    let model = makeModel()
    model.select(.lines(side: .new, from: 9, to: 10))
    let current = Self.documentWithFileInFront(following: Fixture.document)
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0 + 3) }
    fates[9] = .gone(before: 10, after: 14)
    fates[10] = .gone(before: 10, after: 14)

    #expect(model.apply(Self.mapping(from: Fixture.document, to: current, fates: fates)))

    #expect(model.selection == nil)
  }

  @Test func textNoFileUsesIsReleased() async {
    let model = makeModel()
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()
    #expect(model.cachedBlobCount.contents == 3)

    // The next document drops the added file b.swift.
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: 1, firstRowID: Fixture.document.nextRowID)
    let a = Fixture.document.files[0]
    builder.appendTextFile(
      status: a.status, old: a.old, new: a.new,
      hunks: [.init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])])
    let current = builder.build()
    var fates = [RowFate](repeating: .gone(before: 7, after: nil), count: Fixture.document.rows.count)
    for index in 0..<8 { fates[index] = .same(index) }

    #expect(model.apply(Self.mapping(from: Fixture.document, to: current, fates: fates)))

    #expect(model.cachedBlobCount.contents == 2)
    #expect(model.text(file: 0, side: .old).content == Fixture.oldA)
  }

  @Test func prefetchLoadsTheVisibleFilesBeforeTheSwap() async {
    let requests = LockIsolated<[String]>([])
    let model = makeModel(requests: requests)
    model.viewportChanged(visibleRows: 0..<8, readingFile: 0, byUser: true)
    await model.settle()
    requests.setValue([])
    let update = Self.shiftedUpdate(Fixture.document)

    await model.prefetch(for: update)
    #expect(requests.value == [])

    // Rows of the new file in front are not visible, so the prefetch did not load it; a visible new file is.
    var fates = update.mapping.fates
    fates[1] = .same(1)
    let reaching = Self.mapping(from: Fixture.document, to: update.document, fates: fates)
    await model.prefetch(for: reaching)
    #expect(requests.value == ["0.swift"])
    #expect(model.apply(reaching))
    #expect(model.text(file: 0, side: .new).content == Self.addedFile)
    #expect(model.text(file: 0, side: .new).highlight != nil)
  }

  /// The fixture with b.swift's new side as given, so tests can empty a file or bring it back.
  static func fixture(generation: Int, firstRowID: RowID, bLines: Int) -> DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: generation, firstRowID: firstRowID)
    let a = Fixture.document.files[0]
    builder.appendTextFile(
      status: a.status, old: a.old, new: a.new,
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    builder.appendTextFile(
      status: .added, old: nil,
      new: FileSide(path: "b.swift", mode: .regular, blob: bLines == 0 ? ObjectID(String(repeating: "e", count: 40)) : Fixture.newB.id, lineCount: bLines),
      hunks: bLines == 0 ? [] : [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: bLines, lines: Array(repeating: .added, count: bLines))])
    let c = Fixture.document.files[2]
    builder.appendFile(status: c.status, old: c.old, new: c.new, content: c.content)
    return builder.build()
  }

  @Test func aSelectionWhoseLastLineIsGoneShrinks() {
    let model = makeModel()
    model.select(.lines(side: .new, from: 9, to: 10))
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0 + 3) }
    fates[10] = .gone(before: 12, after: 14)

    model.apply(Self.mapping(from: Fixture.document, to: Self.documentWithFileInFront(following: Fixture.document), fates: fates))

    // Not 12...14: the line after the deleted one was never selected.
    #expect(model.selection?.rows == 12...12)
  }

  @Test func aSelectionWhoseFirstLineIsGoneShrinks() {
    let model = makeModel()
    model.select(DiffSelection(side: .new, anchor: TextPosition(row: 10, offset: 2), head: TextPosition(row: 9, offset: 1), granularity: .character))
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0 + 3) }
    fates[9] = .gone(before: 11, after: 13)

    model.apply(Self.mapping(from: Fixture.document, to: Self.documentWithFileInFront(following: Fixture.document), fates: fates))

    // The anchor follows its line; the gone end moves inside, to the start of the next surviving line.
    #expect(model.selection?.anchor == TextPosition(row: 13, offset: 2))
    #expect(model.selection?.head == TextPosition(row: 13, offset: 0))
  }

  @Test func whileNewTextFailsThePreviousVersionShows() async {
    // a.swift's new side changes blob; its new text cannot be rebuilt, as when git reads a file mid-write.
    let changed = Fixture.content("5", lines: ["changed first line"] + (2...19).map { "new \($0)" })
    let current = Self.fixture(generation: 1, firstRowID: Fixture.document.nextRowID, bLines: 3)
    var currentWithNewBlob = current
    currentWithNewBlob.files[0].new?.blob = changed.id
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          let blob = request.file.side(request.side)!.blob!
          if blob == changed.id { throw DiffClientError.noContent(path: request.file.path, side: request.side) }
          return Fixture.content(for: blob)!
        })
      $0.highlighter = .preview
      $0.continuousClock = TestClock()
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()
    var links = [FileLink?](repeating: nil, count: 3)
    links[0] = FileLink(file: 0, map: LineMap(from: Fixture.newA, to: changed), renamed: false)
    let update = DocumentUpdate(
      document: currentWithNewBlob,
      mapping: RowMapping(
        fromGeneration: 0, toGeneration: 1, fates: Fixture.document.rows.indices.map { .same($0) },
        oldLinks: [FileLink?](repeating: nil, count: 3), newLinks: links))

    #expect(model.apply(update))
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()

    let side = model.text(file: 0, side: .new)
    #expect(side.failed)
    #expect(side.fallback?.content == Fixture.newA)
    // Line 5 is unchanged, so it shows the previous version's line 5; line 1 is new and has none.
    #expect(side.fallback?.line(forCurrent: 5) == 5)
    #expect(side.fallback?.line(forCurrent: 1) == nil)
    #expect(model.textSource(blob: Fixture.newA.id)?.content == Fixture.newA)
  }

  @Test func aCursorDisplacedByAnEmptyFileComesBack() {
    let model = makeModel()
    model.click(row: 10, side: .new)
    // b.swift is caught empty: its three line rows are gone, and the cursor moves on to c.png's notice.
    let empty = Self.fixture(generation: 1, firstRowID: Fixture.document.nextRowID, bLines: 0)
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0) }
    for row in 9...11 { fates[row] = .gone(before: 8, after: 10) }
    fates[12] = .same(9)
    fates[13] = .same(10)
    #expect(model.apply(Self.mapping(from: Fixture.document, to: empty, fates: fates)))
    #expect(model.cursor == DiffCursor(row: 10, side: .new))

    // The next refresh has b.swift back, so the cursor returns to its line.
    let back = Self.fixture(generation: 2, firstRowID: empty.nextRowID, bLines: 3)
    let fatesBack: [RowFate] = [.same(0), .same(1), .same(2), .same(3), .same(4), .same(5), .same(6), .same(7), .same(8), .same(12), .same(13)]
    #expect(model.apply(Self.mapping(from: empty, to: back, fates: fatesBack)))

    #expect(model.cursor == DiffCursor(row: 10, side: .new))
    #expect(model.document.rows[10].newLine == 2)
  }

  @Test func aDisplacedCursorStaysWhereTheReaderMovedIt() {
    let model = makeModel()
    model.click(row: 10, side: .new)
    let empty = Self.fixture(generation: 1, firstRowID: Fixture.document.nextRowID, bLines: 0)
    var fates: [RowFate] = Fixture.document.rows.indices.map { .same($0) }
    for row in 9...11 { fates[row] = .gone(before: 8, after: 10) }
    fates[12] = .same(9)
    fates[13] = .same(10)
    model.apply(Self.mapping(from: Fixture.document, to: empty, fates: fates))
    model.click(row: 5, side: .new)

    let back = Self.fixture(generation: 2, firstRowID: empty.nextRowID, bLines: 3)
    let fatesBack: [RowFate] = [.same(0), .same(1), .same(2), .same(3), .same(4), .same(5), .same(6), .same(7), .same(8), .same(12), .same(13)]
    model.apply(Self.mapping(from: empty, to: back, fates: fatesBack))

    #expect(model.cursor == DiffCursor(row: 5, side: .new))
  }

  @Test func loadsTheNewDocumentStillShowsKeepGoing() async {
    let gate = AsyncStream<Void>.makeStream()
    let requests = LockIsolated<[String]>([])
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          requests.withValue { $0.append(request.file.path) }
          if request.file.path == "b.swift" { for await _ in gate.stream { break } }
          return Fixture.content(for: request.file.side(request.side)!.blob!)!
        })
      $0.highlighter = .preview
      $0.continuousClock = TestClock()
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.viewportChanged(visibleRows: 9..<12, readingFile: 1, byUser: true)
    // b.swift's load is waiting at the gate when the refresh arrives; the new document still shows it.
    while !requests.value.contains("b.swift") { await Task.yield() }

    #expect(model.apply(Self.shiftedUpdate(Fixture.document)))
    gate.continuation.yield()
    await model.settle()

    #expect(model.text(file: 2, side: .new).content == Fixture.newB)
    #expect(requests.value.filter { $0 == "b.swift" }.count == 1)
  }

  @Test func refreshesWaitForTheMouse() async {
    let model = makeModel()
    let released = LockIsolated(false)
    model.mouseTrackingChanged(true)
    let waiter = Task {
      await model.waitForMouseUp()
      released.setValue(true)
    }
    await Task.yield()
    #expect(!released.value)

    model.mouseTrackingChanged(false)
    await waiter.value

    #expect(released.value)
  }

  @Test func thePrefetchGivesUpAtItsLimitAndCancelsItsWork() async {
    // The limit passes at once, so the load that never finishes is given up and cancelled.
    let clock = ImmediateClock()
    let cancelled = LockIsolated(false)
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in
          if request.file.path == "0.swift" {
            // Blocks until the prefetch gives up and cancels it.
            do { try await Task.sleep(for: .seconds(3_600)) } catch { cancelled.setValue(true) }
            throw CancellationError()
          }
          return Fixture.content(for: request.file.side(request.side)!.blob!)!
        })
      $0.highlighter = .preview
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
    model.viewportChanged(visibleRows: 0..<8, readingFile: 0, byUser: true)
    await model.settle()
    let update = Self.shiftedUpdate(Fixture.document)
    var fates = update.mapping.fates
    fates[1] = .same(1)
    let reaching = Self.mapping(from: Fixture.document, to: update.document, fates: fates)

    await model.prefetch(for: reaching, limit: .milliseconds(250))
    // The cancelled load notices on its own task, so the test waits for it, bounded only if it fails.
    for _ in 0..<60_000 where !cancelled.value { try? await Task.sleep(for: .milliseconds(1)) }

    #expect(cancelled.value)
    #expect(model.apply(reaching))
    #expect(model.text(file: 0, side: .new).content == nil)
  }

}

/// The view keeps the reader's place across a refresh and tiles once.
@MainActor
@Suite struct RefreshViewTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// One file of `count` context rows starting at `first`, after its header.
  static func document(lines count: Int, generation: Int = 0, firstRowID: RowID = RowID(0)) -> DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: generation, firstRowID: firstRowID)
    let side = FileSide(path: "long.swift", mode: .regular, blob: ObjectID(String(repeating: "9", count: 40)), lineCount: count)
    builder.appendTextFile(
      status: .modified, old: side, new: side,
      hunks: [.init(oldStart: 1, oldCount: count, newStart: 1, newCount: count, lines: Array(repeating: .context, count: count))])
    return builder.build()
  }

  @Test func theTopRowKeepsItsPlaceWhenRowsAreInsertedAbove() {
    let previous = Self.document(lines: 300)
    let model = withDependencies {
      $0.diff = DiffClient(document: { _, _, _ in previous }, content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: previous, repository: repository)
    }
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.top(of: 100) + 7, forCommand: false)
    let topBefore = view.layout.row(at: scrollView.readingViewport.minY)!
    let offsetBefore = view.layout.top(of: topBefore) - scrollView.visibleTop
    let tilesBefore = view.tileCount

    // Ten rows inserted above: previous row i is now row i + 10, except the header.
    let current = Self.document(lines: 310, generation: 1, firstRowID: previous.nextRowID)
    let fates: [RowFate] = previous.rows.indices.map { $0 == 0 ? .same(0) : .same($0 + 10) }
    let links = [FileLink?](repeating: nil, count: 1)
    #expect(
      model.apply(
        DocumentUpdate(
          document: current,
          mapping: RowMapping(fromGeneration: 0, toGeneration: 1, fates: fates, oldLinks: links, newLinks: links))))

    let offsetAfter = view.layout.top(of: topBefore + 10) - scrollView.visibleTop
    #expect(offsetAfter == offsetBefore)
    #expect(view.tileCount == tilesBefore + 1)
    #expect(view.replacements == 1)
  }
}
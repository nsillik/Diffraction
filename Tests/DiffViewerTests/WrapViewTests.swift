import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// Long lines wrapped in the view (issue #44): row heights, hit-testing, marks, resizing, and the reader's
/// place.
@MainActor
@Suite struct WrapViewTests {
  /// Each test's windows, kept open until it ends.
  let openWindows = OpenWindows()

  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// A sentence of `words` words, which wraps in a narrow column.
  static func sentence(_ words: Int, from first: Int = 0) -> String {
    (first..<(first + words)).map { "word\($0)" }.joined(separator: " ")
  }

  static let old = FileContent(id: ObjectID(String(repeating: "a", count: 40)), utf8: Array("let short = 1\n".utf8))
  static let new = FileContent(
    id: ObjectID(String(repeating: "b", count: 40)), utf8: Array(("    let long = \"" + sentence(60) + "\"\n").utf8))

  /// One change: a short old line beside a long new one.
  static var changeDocument: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .modified, old: FileSide(path: "a.swift", mode: .regular, blob: old.id, lineCount: 1),
      new: FileSide(path: "a.swift", mode: .regular, blob: new.id, lineCount: 1),
      hunks: [.init(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: [.removed, .added])])
    return builder.build()
  }

  /// `lines` context rows, each a line long enough to wrap.
  static func longDocument(lines: Int) -> (DiffDocument, FileContent) {
    let content = FileContent(
      id: ObjectID(String(repeating: "c", count: 40)),
      utf8: Array((1...lines).map { "let line\($0) = \"\(sentence(30, from: $0))\"\n" }.joined().utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    let side = FileSide(path: "long.swift", mode: .regular, blob: content.id, lineCount: lines)
    builder.appendTextFile(
      status: .modified, old: side, new: side,
      hunks: [.init(oldStart: 1, oldCount: lines, newStart: 1, newCount: lines, lines: Array(repeating: .context, count: lines))])
    return (builder.build(), content)
  }

  func makeView(_ document: DiffDocument, contents: [FileContent], wraps: Bool = true, width: CGFloat = 900)
    -> (DiffViewModel, DiffScrollView, NSWindow)
  {
    let byID = Dictionary(uniqueKeysWithValues: contents.map { ($0.id, $0) })
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in document },
        content: { _, request in byID[request.file.side(request.side)!.blob!]! })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
    let scrollView = DiffScrollView(model: model, wrapsLines: wraps)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: width, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    openWindows.keep(window)
    return (model, scrollView, window)
  }

  func changeRow(_ document: DiffDocument) -> Int {
    document.rows.firstIndex { $0.kind == .change }!
  }

  @Test func aWrappedRowIsAsTallAsItsTallerSide() async {
    let document = Self.changeDocument
    let (model, scrollView, _) = makeView(document, contents: [Self.old, Self.new])
    await model.settle()
    let view = scrollView.diffView
    let row = changeRow(document)

    let content = view.content(forRow: row)
    let newWrap = try! #require(content.new?.text.wrap)
    #expect(content.old?.text.wrap == .single)
    #expect(newWrap.lineCount > 2)
    #expect(newWrap.indent == 4)
    #expect(view.layout.height(of: row) == view.metrics.lineHeight * CGFloat(newWrap.lineCount))
    // Every visual line fits its column, so nothing scrolls sideways.
    #expect(view.maximumHorizontalOffset == 0)
  }

  @Test func withoutWrappingRowsAreOneLineAndScrollSideways() async {
    let document = Self.changeDocument
    let (model, scrollView, _) = makeView(document, contents: [Self.old, Self.new], wraps: false)
    await model.settle()
    let view = scrollView.diffView
    #expect(view.layout.height(of: changeRow(document)) == view.metrics.lineHeight)
    #expect(view.content(forRow: changeRow(document)).new?.text.wrap == nil)
    #expect(view.maximumHorizontalOffset > 0)
  }

  @Test func aClickOnAContinuationLineFindsItsCharacter() async throws {
    let document = Self.changeDocument
    let (model, scrollView, _) = makeView(document, contents: [Self.old, Self.new])
    await model.settle()
    let view = scrollView.diffView
    let row = changeRow(document)
    let wrap = try #require(view.content(forRow: row).new?.text.wrap)
    let lineHeight = view.metrics.lineHeight
    let text = view.columns.text(.new)
    // Three characters into the second visual line, which starts after the four-column indent.
    let x = text.minX + view.metrics.textInset + view.metrics.advance * (CGFloat(wrap.indent) + 3.2)
    let hit = try #require(view.position(at: CGPoint(x: x, y: view.layout.top(of: row) + lineHeight * 1.5), side: .new))

    #expect(hit.row == row)
    #expect(hit.offset == wrap.breaks[0] + 3)
    // Past the end of a visual line is its end, not the next line's start.
    let far = try #require(view.position(at: CGPoint(x: text.maxX - 2, y: view.layout.top(of: row) + 2), side: .new))
    #expect(far.offset == wrap.breaks[0])
  }

  @Test func resizingWrapsAgain() async {
    let document = Self.changeDocument
    let (model, scrollView, window) = makeView(document, contents: [Self.old, Self.new])
    await model.settle()
    let view = scrollView.diffView
    let row = changeRow(document)
    let narrow = view.layout.height(of: row)

    window.setContentSize(NSSize(width: 1_800, height: 500))
    window.layoutIfNeeded()

    #expect(view.layout.height(of: row) < narrow)
    #expect(view.layout.height(of: row) == view.metrics.lineHeight * CGFloat(view.content(forRow: row).new!.text.wrap!.lineCount))
  }

  @Test func turningWrappingOnAndOffKeepsTheRowBeingRead() async {
    let (document, content) = Self.longDocument(lines: 300)
    let (model, scrollView, _) = makeView(document, contents: [content], wraps: false)
    await model.settle()
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.scrollTarget(revealingAtTop: 150), forCommand: false)
    await model.settle()
    let reading = { view.layout.row(at: scrollView.readingViewport.minY) }
    let before = reading()

    scrollView.wrapsLines = true
    #expect(reading() == before)
    #expect(view.layout.height(of: before!) > view.metrics.lineHeight)

    scrollView.wrapsLines = false
    #expect(reading() == before)
    #expect(view.layout.height(of: before!) == view.metrics.lineHeight)
  }

  /// A long document's rows near the viewport are counted at once, and the rest off the main actor.
  @Test func aLongDocumentIsCountedOffTheMainActor() async throws {
    let (document, content) = Self.longDocument(lines: DiffDocumentView.wrapRowsCountedAtOnce + 500)
    let (model, scrollView, _) = makeView(document, contents: [content], wraps: false)
    await model.settle()
    let view = scrollView.diffView
    let first = try #require(document.rows.firstIndex { $0.kind == .context })

    scrollView.wrapsLines = true

    #expect(view.layout.height(of: first) > view.metrics.lineHeight)
    let task = try #require(view.wrapTask)
    let last = document.rows.count - 1
    #expect(view.layout.height(of: last) == view.metrics.lineHeight)
    await task.value
    #expect(view.layout.height(of: last) > view.metrics.lineHeight)
    #expect(view.wrapTask == nil)
  }

  /// A few very long lines, such as minified code, are counted off the main actor too, by their bytes.
  @Test func longLinesAreCountedOffTheMainActorByTheirBytes() async throws {
    let lines = 8
    let words = DiffDocumentView.wrapBytesCountedAtOnce / lines / 5
    let content = FileContent(
      id: ObjectID(String(repeating: "e", count: 40)),
      utf8: Array((1...lines).map { "\(Self.sentence(words, from: $0))\n" }.joined().utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    let side = FileSide(path: "min.js", mode: .regular, blob: content.id, lineCount: lines)
    builder.appendTextFile(
      status: .modified, old: side, new: side,
      hunks: [.init(oldStart: 1, oldCount: lines, newStart: 1, newCount: lines, lines: Array(repeating: .context, count: lines))])
    let document = builder.build()
    let (model, scrollView, _) = makeView(document, contents: [content], wraps: false)
    await model.settle()
    let view = scrollView.diffView

    scrollView.wrapsLines = true

    let task = try #require(view.wrapTask)
    await task.value
    let last = document.rows.count - 1
    #expect(view.layout.height(of: last) == view.metrics.lineHeight * CGFloat(view.content(forRow: last).new!.text.wrap!.lineCount))
  }

  /// A file whose text arrives while the rest are counted off the main actor keeps its counts when that count
  /// lands, though its text is not in the count's snapshot.
  @Test func textThatArrivesWhileCountingIsCountedToo() async throws {
    let (long, content) = Self.longDocument(lines: DiffDocumentView.wrapRowsCountedAtOnce + 500)
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    let side = FileSide(path: "long.swift", mode: .regular, blob: content.id, lineCount: long.files[0].new!.lineCount)
    builder.appendTextFile(
      status: .modified, old: side, new: side,
      hunks: [.init(oldStart: 1, oldCount: side.lineCount, newStart: 1, newCount: side.lineCount, lines: Array(repeating: .context, count: side.lineCount))])
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "z.swift", mode: .regular, blob: Self.new.id, lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    let document = builder.build()
    let (model, scrollView, _) = makeView(document, contents: [content, Self.new], wraps: false)
    await model.settle()
    let view = scrollView.diffView
    let last = document.files[1].rows.upperBound - 1
    #expect(model.text(file: 1, side: .new).content == nil)

    scrollView.wrapsLines = true
    let task = try #require(view.wrapTask)
    await model.ensureText(files: [1], side: .new)
    await task.value

    #expect(view.layout.height(of: last) == view.metrics.lineHeight * CGFloat(view.content(forRow: last).new!.text.wrap!.lineCount))
    #expect(view.layout.height(of: last) > view.metrics.lineHeight)
  }

  /// Going to a match deep in a wrapped line scrolls to its visual line, not to the row's top.
  @Test func goingToAMatchShowsItsVisualLine() async throws {
    let content = FileContent(
      id: ObjectID(String(repeating: "d", count: 40)), utf8: Array((Self.sentence(1_500) + " needle\n").utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "one.txt", mode: .regular, blob: content.id, lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    let document = builder.build()
    let byID = [content.id: content]
    let clock = TestClock()
    let model = withDependencies {
      $0.diff = DiffClient(document: { _, _, _ in document }, content: { _, request in byID[request.file.side(request.side)!.blob!]! })
      $0.highlighter = .preview
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
    let scrollView = DiffScrollView(model: model, wrapsLines: true)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    await model.settle()
    let view = scrollView.diffView
    let row = try #require(document.rows.firstIndex { $0.kind == .change })
    #expect(view.layout.height(of: row) > scrollView.visibleArea.height * 4)

    model.search("needle")
    await clock.advance(by: DiffViewModel.searchDelay)
    await model.searchTask?.value

    let match = try #require(model.searchMatches.first)
    let span = try #require(view.textSpan(row: row, side: .new, offset: match.range.lowerBound))
    #expect(span.lowerBound > view.layout.top(of: row) + scrollView.visibleArea.height)
    #expect(scrollView.readingViewport.contains(CGPoint(x: 1, y: span.lowerBound)))
    withExtendedLifetime(window) {}
  }

  /// A wrapped row much taller than the window is drawn in a few tiles around the viewport, wherever it is
  /// scrolled to, never as one bitmap as tall as the row.
  @Test func aVeryTallRowIsDrawnInTilesNearTheViewport() async throws {
    let content = FileContent(
      id: ObjectID(String(repeating: "f", count: 40)), utf8: Array((Self.sentence(6_000) + "\n").utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "one.txt", mode: .regular, blob: content.id, lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    let document = builder.build()
    let (model, scrollView, _) = makeView(document, contents: [content])
    await model.settle()
    let view = scrollView.diffView
    let row = try #require(document.rows.firstIndex { $0.kind == .change })
    let height = view.layout.height(of: row)
    #expect(height > DiffRenderer.wrappedTileHeight * 8)

    for fraction in [0.0, 0.5, 0.9] {
      scrollView.scroll(toVisibleTop: view.layout.top(of: row) + height * fraction, forCommand: false)
      let rowView = try #require(view.rowView(forRow: row))
      #expect(!rowView.needsTextReveal(view.visibleSpan(ofRow: row)), "at \(fraction)")
      #expect((1...4).contains(rowView.textTileCount(.new)), "at \(fraction)")
    }
  }

  /// A wrapped row a little taller than a tile is drawn in tiles too, not as one bitmap.
  @Test func aRowTallerThanATileIsDrawnInTiles() async throws {
    let content = FileContent(
      id: ObjectID(String(repeating: "f", count: 40)), utf8: Array((Self.sentence(600) + "\n").utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "one.txt", mode: .regular, blob: content.id, lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    let document = builder.build()
    let (model, scrollView, _) = makeView(document, contents: [content])
    await model.settle()
    let view = scrollView.diffView
    let row = try #require(document.rows.firstIndex { $0.kind == .change })
    let height = view.layout.height(of: row)
    #expect(height > DiffRenderer.wrappedTileHeight)
    #expect(height < DiffRenderer.wrappedTileHeight * 4)

    let rowView = try #require(view.rowView(forRow: row))
    #expect(rowView.textTileCount(.new) > 0)
    #expect(!rowView.needsTextReveal(view.visibleSpan(ofRow: row)))
  }

  /// A tall row that enters the viewport draws its first tile only. The next is drawn within half a tile of it.
  @Test func tilesAreDrawnHalfATileAhead() {
    let tile = DiffRenderer.wrappedTileHeight
    #expect(RowView.tiles(near: 0..<20, height: tile * 4) == 0...0)
    #expect(RowView.tiles(near: 0..<(tile * 0.6), height: tile * 4) == 0...1)
    #expect(RowView.tiles(near: (tile * 1.6)..<(tile * 2.4), height: tile * 4) == 1...2)
    #expect(RowView.tiles(near: (tile * 3.9)..<(tile * 4), height: tile * 4) == 3...3)
  }

  /// A tall row just above the viewport keeps its bottom tiles, so scrolling back to it draws nothing again.
  @Test func aTallRowAboveTheViewportKeepsItsBottomTiles() async throws {
    let content = FileContent(
      id: ObjectID(String(repeating: "f", count: 40)),
      utf8: Array((Self.sentence(600) + "\n" + Self.sentence(600) + "\n").utf8))
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "two.txt", mode: .regular, blob: content.id, lineCount: 2),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    let document = builder.build()
    let (model, scrollView, _) = makeView(document, contents: [content])
    await model.settle()
    let view = scrollView.diffView
    let row = try #require(document.rows.firstIndex { $0.kind == .change })
    let height = view.layout.height(of: row)
    #expect(height > DiffRenderer.wrappedTileHeight * 1.5)
    let bottom = view.layout.top(of: row) + height

    // The row's last lines are on screen, then just above it.
    view.scroll(CGPoint(x: 0, y: bottom - 40))
    view.tile()
    view.scroll(CGPoint(x: 0, y: bottom + 40))
    view.tile()
    #expect(view.tilingRect.minY > bottom)
    #expect(view.visibleSpan(ofRow: row) == (height - view.metrics.lineHeight)..<height)

    let drawn = view.renderer.bitmapsDrawn
    view.scroll(CGPoint(x: 0, y: bottom - 40))
    view.tile()
    #expect(view.tilingRect.minY < bottom)
    #expect(view.renderer.bitmapsDrawn == drawn)
  }

  /// A count for a width the window has left stops, rather than running to the end beside the next one.
  @Test func aCancelledCountStops() async {
    let (document, content) = Self.longDocument(lines: 500)
    let source = WrapSource(
      rows: document.rows, sides: [[.content(content), .content(content)]], unified: false, columns: [40, 40])

    let cancelled = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return source.lineCountsUnlessCancelled()
    }.value
    #expect(cancelled == nil)

    let finished = await Task { source.lineCountsUnlessCancelled() }.value
    #expect(finished == source.lineCounts(in: 0..<document.rows.count))
  }

  /// A mark across a break is drawn on both visual lines.
  @Test func aMarkAcrossABreakIsOnEveryVisualLineItCovers() async throws {
    let document = Self.changeDocument
    let (model, scrollView, _) = makeView(document, contents: [Self.old, Self.new])
    await model.settle()
    let view = scrollView.diffView
    let row = changeRow(document)
    let key = try #require(view.content(forRow: row).new?.text)
    let wrap = try #require(key.wrap)
    guard case let .line(drawn) = key.content, let line = view.typesetLine(drawn.key) else {
      Issue.record("Expected the line's text")
      return
    }
    let visuals = (0..<wrap.lineCount).map { line.visualLine($0, wrap: wrap) }
    let rects = view.renderer.rects((wrap.breaks[0] - 3)..<(wrap.breaks[0] + 3), visuals: visuals, line: line)

    #expect(rects.count == 2)
    #expect(rects.map(\.minY) == [0, view.metrics.lineHeight])
    // The second part starts after the indent.
    #expect(rects[1].minX == CGFloat(wrap.indent) * view.metrics.advance)
  }
}

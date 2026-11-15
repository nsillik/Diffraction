import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// The view itself: tiling, recycling, redrawing when text arrives, and keeping the reader's place.
@MainActor
@Suite struct DiffViewTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  static let content = FileContent(
    id: ObjectID(String(repeating: "9", count: 40)),
    utf8: Array((1...400).map { "let value\($0) = \($0)\n" }.joined().utf8))

  /// One file of context rows, `inserted` rows below its header.
  static func document(lines: Int, inserted: Int = 0, generation: Int = 0, firstRowID: RowID = RowID(0)) -> DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison, generation: generation, firstRowID: firstRowID)
    let side = FileSide(path: "long.swift", mode: .regular, blob: content.id, lineCount: 400)
    builder.appendTextFile(
      status: .modified, old: side, new: side,
      hunks: [
        .init(
          oldStart: 1, oldCount: lines, newStart: 1, newCount: lines + inserted,
          lines: Array(repeating: .added, count: inserted) + Array(repeating: .context, count: lines))
      ])
    return builder.build()
  }

  func makeView(_ document: DiffDocument) -> (DiffViewModel, DiffScrollView, NSWindow) {
    let content = Self.content
    let model = withDependencies {
      $0.diff = DiffClient(document: { _, _, _ in document }, content: { _, _ in content })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    return (model, scrollView, window)
  }

  @Test func onlyRowsNearTheViewportHaveViews() {
    let (_, scrollView, window) = makeView(Self.document(lines: 300))
    let view = scrollView.diffView
    let rowHeight = view.metrics.lineHeight
    let limit = Int((window.contentView!.bounds.height + 2 * 240) / rowHeight) + 3

    #expect(view.tiledRowViews.count <= limit)
    scrollView.scroll(toVisibleTop: view.layout.height, forCommand: false)

    let indices = view.tiledRowViews.map(\.rowIndex)
    #expect(view.tiledRowViews.count <= limit)
    #expect(indices.max() == view.layout.rowCount - 1)
    #expect(indices.min()! > 100)
  }

  @Test func everyTiledRowDrawsItsTextOnceItArrives() async {
    let (model, scrollView, _) = makeView(Self.document(lines: 300))
    let view = scrollView.diffView
    // Before the text arrives, rows draw placeholders.
    #expect(view.tiledRowViews.allSatisfy { if case .placeholder = $0.drawnTextKey(.new)?.content { true } else { false } })

    await model.settle()

    for rowView in view.tiledRowViews {
      let expected = view.content(forRow: rowView.rowIndex)
      #expect(rowView.drawnTextKey(.old) == expected.old?.text)
      #expect(rowView.drawnTextKey(.new) == expected.new?.text)
      // Drawn uncoloured first, the row has redrawn with its colours.
      if case let .line(drawn) = rowView.drawnTextKey(.new)?.content {
        #expect(drawn.key.highlighted)
      } else {
        Issue.record("Row \(rowView.rowIndex) has no text")
      }
    }
  }

  @Test func aReloadKeepsTheTopRowInPlaceAndTilesOnce() {
    let previous = Self.document(lines: 300)
    let (model, scrollView, _) = makeView(previous)
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.top(of: 100) + 7, forCommand: false)
    let top = view.layout.row(at: scrollView.readingViewport.minY)!
    let offset = view.layout.top(of: top) - scrollView.visibleTop
    let tiles = view.tileCount

    // Ten added lines above: previous row i shows the same line at row i + 10.
    model.replaceDocument(Self.document(lines: 300, inserted: 10, generation: 1, firstRowID: previous.nextRowID))

    #expect(view.layout.top(of: top + 10) - scrollView.visibleTop == offset)
    #expect(view.tileCount == tiles + 1)
    #expect(view.replacements == 1)
  }
}

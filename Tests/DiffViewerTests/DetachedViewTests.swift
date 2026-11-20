import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// A diff view outside a window does no layout, and catches up when it is shown again (issue #62).
///
/// Turning on Changes Since removed the review's diff from the window while its view stayed alive. Re-anchoring
/// then loaded every changed file's text through the review's model, and each file laid out the detached view
/// for every row of the document, because a view outside any window has an unbounded visible rect.
@MainActor
struct DetachedViewTests {
  let repository = Repository(
    topLevel: "/tmp/project", gitDirectory: "/tmp/project/.git", commonDirectory: "/tmp/project/.git",
    head: .branch("main", commit: nil), disablesFSMonitor: true)

  /// `count` modified files of `lines` lines each, every line long enough to wrap, and their texts.
  static func manyFiles(_ count: Int, lines: Int) -> (DiffDocument, [FileContent]) {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    var contents: [FileContent] = []
    for file in 0..<count {
      let text = (1...lines).map { line in
        "let value\(file)_\(line) = \"" + (0..<30).map { "word\($0)" }.joined(separator: " ") + "\"\n"
      }.joined()
      let old = FileContent(id: GitHash.blobID(Array(("// old\n" + text).utf8)), utf8: Array(("// old\n" + text).utf8))
      let new = FileContent(id: GitHash.blobID(Array(("// new\n" + text).utf8)), utf8: Array(("// new\n" + text).utf8))
      contents += [old, new]
      builder.appendTextFile(
        status: .modified,
        old: FileSide(path: "f\(file).swift", mode: .regular, blob: old.id, lineCount: lines + 1),
        new: FileSide(path: "f\(file).swift", mode: .regular, blob: new.id, lineCount: lines + 1),
        hunks: [
          .init(
            oldStart: 1, oldCount: lines + 1, newStart: 1, newCount: lines + 1,
            lines: [.removed, .added] + Array(repeating: .context, count: lines))
        ])
    }
    return (builder.build(), contents)
  }

  func makeModel(_ document: DiffDocument, contents: [FileContent]) -> DiffViewModel {
    let byID = Dictionary(contents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in document },
        content: { _, request in byID[request.file.side(request.side)!.blob!]! })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
  }

  /// Loads both sides of every file through the model, as rule 5 of re-anchoring did.
  func loadEveryFile(_ model: DiffViewModel) async {
    for file in model.document.files.indices {
      for side in DiffSide.allCases { _ = await model.content(file: file, side: side) }
    }
    await model.settle()
  }

  @Test func aViewOutsideAnyWindowLaysOutNoRowsAsTextArrives() async {
    let (document, contents) = Self.manyFiles(40, lines: 30)
    let model = makeModel(document, contents: contents)
    let view = DiffDocumentView(model: model, wrapsLines: true)
    view.setFrameSize(NSSize(width: 900, height: 0))

    await loadEveryFile(model)
    #expect(view.tiledRowViews.isEmpty)
    #expect(view.tiledHeaderViews.isEmpty)
    #expect(view.tilingRect == .zero)
  }

  @Test(arguments: [true, false])
  func aViewThatLeavesItsWindowStopsHearingFromItsModel(wraps: Bool) async {
    let (document, contents) = Self.manyFiles(40, lines: 30)
    let model = makeModel(document, contents: contents)
    let scrollView = DiffScrollView(model: model, wrapsLines: wraps)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    let view = scrollView.diffView
    #expect(!view.tiledRowViews.isEmpty)
    #expect(model.view === view)

    // SwiftUI removes the scroll view, as when the changes since a round show, and something keeps the view.
    window.contentView = nil
    #expect(view.isDetached)
    #expect(model.view == nil)
    #expect(view.tiledRowViews.isEmpty)
    let tiles = view.tileCount

    // Every file's text arrives and the document is replaced, as re-anchoring and a live refresh do.
    await loadEveryFile(model)
    model.setLayout(.unified)
    #expect(view.tileCount == tiles)
    #expect(view.tiledRowViews.isEmpty)

    // Shown again, the view catches up: its rows tile in the new layout, and lines wrap again.
    window.contentView = scrollView
    window.layoutIfNeeded()
    #expect(!view.isDetached)
    #expect(model.view === view)
    #expect(!view.tiledRowViews.isEmpty)
    #expect(view.tiledRowViews.count < 200)
    #expect(view.columns.unified)
    if wraps {
      let firstLine = view.model.document.rows.firstIndex { $0.kind == .context }
      #expect(firstLine.map { view.layout.height(of: $0) > view.metrics.lineHeight } == true)
    }
  }

  @Test func oneTileLaysOutNoMoreThanItsLimit() async {
    let (document, contents) = Self.manyFiles(4, lines: 30)
    let model = makeModel(document, contents: contents)
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    let view = scrollView.diffView
    #expect(view.tiledRowViews.count + view.tiledHeaderViews.count > 10)

    view.maximumTiledRows = 10
    view.tile(forceUpdate: true)
    #expect(view.tiledRowViews.count + view.tiledHeaderViews.count == 10)
  }

  /// A view shown with another model, such as the next commit's, no longer hears from the previous one.
  @Test func aViewGivenAnotherModelLetsGoOfThePreviousOne() async {
    let (document, contents) = Self.manyFiles(2, lines: 5)
    let first = makeModel(document, contents: contents)
    let second = makeModel(document, contents: contents)
    let scrollView = DiffScrollView(model: first)
    #expect(first.view === scrollView.diffView)
    scrollView.setModel(second)
    #expect(first.view == nil)
    #expect(second.view === scrollView.diffView)
  }
}

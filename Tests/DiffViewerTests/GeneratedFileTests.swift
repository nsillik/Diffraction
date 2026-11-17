import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// A generated file collapsed to its counts, with Show Diff.
@MainActor
@Suite struct GeneratedFileTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// a.swift from the fixture, then a lockfile collapsed to +40 −2: rows 0 to 7, then 8 (header) and 9 (notice).
  var document: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendTextFile(
      status: .modified,
      old: FileSide(path: "a.swift", mode: .regular, blob: Fixture.oldA.id, lineCount: 20),
      new: FileSide(path: "a.swift", mode: .regular, blob: Fixture.newA.id, lineCount: 19),
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    builder.appendFile(
      status: .modified, old: FileSide(path: "package-lock.json", mode: .regular, blob: nil),
      new: FileSide(path: "package-lock.json", mode: .regular, blob: nil), content: .generated(added: 40, removed: 2))
    return builder.build()
  }

  func makeView() -> (DiffViewModel, DiffScrollView, NSWindow) {
    let document = document
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in document },
        content: { _, request in Fixture.content(for: request.file.side(request.side)!.blob!)! })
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

  @Test func theNoticeShowsItsCountsAndAShowDiffButton() {
    let (model, scrollView, _) = makeView()
    let view = scrollView.diffView
    #expect(model.isGeneratedNotice(9))
    #expect(!model.isGeneratedNotice(8))
    let content = view.content(forRow: 9)
    #expect(content.label == "Generated file, collapsed: +40 \u{2212}2")
    #expect(content.buttons == [.showDiff])
    #expect(view.header(forFile: 1).added == 40)
  }

  @Test func aClickReturnOrVoiceOverAsksToShowTheDiff() {
    let (model, scrollView, window) = makeView()
    let view = scrollView.diffView
    var requested: [String] = []
    model.generatedFileShowRequested = { requested.append($0) }

    let point = CGPoint(x: view.bounds.width - 20, y: view.layout.top(of: 9) + 4)
    let event = NSEvent.mouseEvent(
      with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    view.mouseDown(with: event)
    #expect(requested == ["package-lock.json"])

    model.click(row: 9, side: .new)
    view.insertNewline(nil)
    #expect(requested.count == 2)

    let element = view.accessibility.children().compactMap { $0 as? DiffCellElement }.first { $0.row == 9 }
    #expect(element?.accessibilityCustomActions()?.map(\.name) == ["Show Diff"])
  }
}

import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// The file the reader is in (issue #20): the cursor's file while the cursor is on screen, otherwise the
/// file at the reading line, unless a file chosen in the sidebar holds.
@MainActor
@Suite struct CurrentFileTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  func makeModel() -> DiffViewModel {
    withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in Fixture.content(for: request.file.side(request.side)!.blob!)! })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
  }

  @Test func theReadingLinesFileWithoutACursorOnScreen() {
    let model = makeModel()
    // Rows 5 to 10: the end of a.swift and the start of b.swift. The reading line is in b.swift.
    model.viewportChanged(visibleRows: 5..<11, readingFile: 1, byUser: true)
    #expect(model.currentFileIndex == 1)
  }

  @Test func theCursorsFileWhileTheCursorIsOnScreen() {
    let model = makeModel()
    model.click(row: 6, side: .new)
    model.viewportChanged(visibleRows: 5..<11, readingFile: 1, byUser: true)
    #expect(model.currentFileIndex == 0)
    // Moving the cursor into the next file moves the current file with it.
    model.moveCursor(.down)
    model.moveCursor(.down)
    #expect(model.cursor?.row == 9)
    #expect(model.currentFileIndex == 1)
    // Once the cursor is scrolled away, the reading line decides.
    model.viewportChanged(visibleRows: 0..<5, readingFile: 0, byUser: true)
    #expect(model.currentFileIndex == 0)
  }

  @Test func aFileChosenInTheSidebarHoldsUntilTheReaderScrolls() {
    let model = makeModel()
    model.fileSelected(2)
    model.viewportChanged(visibleRows: 9..<14, readingFile: 1, byUser: false)
    #expect(model.currentFileIndex == 2)
    // Scrolling ends the hold. The cursor, on file 2's notice at row 13, is off screen here.
    model.viewportChanged(visibleRows: 8..<12, readingFile: 1, byUser: true)
    #expect(model.currentFileIndex == 1)
  }
}

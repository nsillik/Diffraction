import AppKit
import Foundation
import Git

@testable import DiffViewer

/// A small document whose rows are known by index.
///
/// | Row | Kind | Old | New |
/// |---|---|---|---|
/// | 0 | header, a.swift (modified) | | |
/// | 1 | collapsed | 1 | 1 |
/// | 2 | context | 5 | 5 |
/// | 3 | change | 6 | 6 |
/// | 4 | change | 7 | |
/// | 5 | context | 8 | 7 |
/// | 6 | context | 9 | 8 |
/// | 7 | collapsed | 10 | 9 |
/// | 8 | header, b.swift (added) | | |
/// | 9 | change | | 1 |
/// | 10 | change | | 2 |
/// | 11 | change | | 3 |
/// | 12 | header, c.png (binary) | | |
/// | 13 | notice | | |
enum Fixture {
  static let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree)

  static let oldA = content("1", lines: (1...20).map { "old \($0)" })
  static let newA = content("2", lines: (1...19).map { "new \($0)" })
  static let newB = content("3", lines: ["let b = 1", "let c = 2", "let d = 3"])

  static var contents: [ObjectID: FileContent] { [oldA.id, newA.id, newB.id].reduce(into: [:]) { $0[$1] = content(for: $1) } }

  static func content(for id: ObjectID) -> FileContent? {
    [oldA, newA, newB].first { $0.id == id }
  }

  static func content(_ seed: String, lines: [String]) -> FileContent {
    FileContent(id: ObjectID(String(repeating: seed, count: 40)), utf8: Array(lines.map { $0 + "\n" }.joined().utf8))
  }

  static var document: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .modified,
      old: FileSide(path: "a.swift", mode: .regular, blob: oldA.id, lineCount: 20),
      new: FileSide(path: "a.swift", mode: .regular, blob: newA.id, lineCount: 19),
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "b.swift", mode: .regular, blob: newB.id, lineCount: 3),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, lines: [.added, .added, .added])])
    builder.appendFile(
      status: .modified, old: FileSide(path: "c.png", mode: .regular, blob: nil),
      new: FileSide(path: "c.png", mode: .regular, blob: nil), content: .binary)
    return builder.build()
  }

  static let metrics = RowMetrics(lineHeight: 10, headerHeight: 30, collapsedHeight: 14, noticeHeight: 24)

  /// The text of a row's line on a side, from the fixture's contents.
  static func line(_ row: DiffRow, _ side: DiffSide) -> String? {
    guard let number = row.line(on: side) else { return nil }
    let file = document.files[row.fileIndex]
    guard let blob = file.side(side)?.blob, let content = content(for: blob) else { return nil }
    return content.line(number)
  }
}

/// Keeps a test's windows until the test ends. A diff view whose window goes away stops hearing from its
/// model (issue #62), so a test that drops its window would see no text arrive.
@MainActor
final class OpenWindows {
  private var windows: [NSWindow] = []

  @discardableResult
  func keep(_ window: NSWindow) -> NSWindow {
    windows.append(window)
    return window
  }
}

extension Fixture {
  /// A repository for models that never run git.
  static let repository = Repository(
    topLevel: "/tmp/project", gitDirectory: "/tmp/project/.git", commonDirectory: "/tmp/project/.git",
    head: .branch("main", commit: nil), disablesFSMonitor: true)
}

import Foundation
import Testing

@testable import Git

/// Side-by-side and unified layouts of the same document (see docs/diff-model.md, "Layouts").
@Suite struct LayoutTests {
  let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree)

  func side(_ path: String, lines: Int, blob: Character) -> FileSide {
    FileSide(path: path, mode: .regular, blob: ObjectID(String(repeating: blob, count: 40)), lineCount: lines)
  }

  /// A 20-line file whose lines 6–8 became two lines, then an added file.
  var document: DiffDocument {
    var builder = DiffDocumentBuilder(comparison: comparison)
    builder.appendTextFile(
      status: .modified, old: side("a.swift", lines: 20, blob: "b"), new: side("a.swift", lines: 19, blob: "c"),
      hunks: [
        .init(
          oldStart: 3, oldCount: 9, newStart: 3, newCount: 8,
          lines: [.context, .context, .context, .removed, .removed, .removed, .added, .added, .context, .context, .context])
      ])
    builder.appendTextFile(
      status: .added, old: nil, new: side("b.swift", lines: 2, blob: "d"),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 2, lines: [.added, .added])])
    return builder.build()
  }

  func lines(_ document: DiffDocument) -> [String] {
    document.rows.map { row in
      "\(row.kind) \(row.oldLine.map(String.init) ?? "-") \(row.newLine.map(String.init) ?? "-")"
    }
  }

  @Test func unifiedPutsRemovedLinesAboveAddedOnes() {
    let sideBySide = document
    let (unified, map) = sideBySide.laidOut(.unified)
    #expect(unified.layout == .unified)
    let block = unified.files[0].hunks[0].rows
    #expect(
      lines(unified)[block] == [
        "context 3 3", "context 4 4", "context 5 5", "change 6 -", "change 7 -", "change 8 -", "change - 6", "change - 7",
        "context 9 8", "context 10 9", "context 11 10",
      ])
    #expect(unified.consistencyProblems() == [])
    #expect(unified.rows.count == sideBySide.rows.count + 2)
    // The added file is the same in both, and keeps its ids.
    #expect(unified.rows[unified.files[1].rows] == sideBySide.rows[sideBySide.files[1].rows])
    // Side by side, row 6 shows old 6 and new 6. Unified, they are rows 6 and 9.
    #expect(sideBySide.rows[6].oldLine == 6 && sideBySide.rows[6].newLine == 6)
    #expect(map.row(6, side: .old) == 6)
    #expect(map.row(6, side: .new) == 9)
    // Old line 8 has no partner, so its new side falls back to the old.
    #expect(map.row(8, side: .new) == 8)
  }

  @Test func newRowsGetFreshIDsAndUnchangedOnesKeepTheirs() {
    let sideBySide = document
    let (unified, _) = sideBySide.laidOut(.unified)
    #expect(Set(unified.rows.map(\.id)).count == unified.rows.count)
    let before = Set(sideBySide.rows.map(\.id))
    let fresh = unified.rows.filter { !before.contains($0.id) }
    // Old 6 and 7, and new 6 and 7, were paired side by side. Old 8 was alone, and keeps its row.
    #expect(fresh.count == 4)
    #expect(fresh.allSatisfy { $0.id >= sideBySide.nextRowID })
    #expect(unified.nextRowID == RowID(sideBySide.nextRowID.rawValue + 4))
  }

  @Test func layingOutBackGivesTheSameRows() {
    let sideBySide = document
    let back = sideBySide.laidOut(.unified).document.laidOut(.sideBySide).document
    #expect(back.layout == .sideBySide)
    #expect(lines(back) == lines(sideBySide))
    #expect(back.files.map(\.rows) == sideBySide.files.map(\.rows))
    #expect(back.files[0].hunks == sideBySide.files[0].hunks)
    #expect(back.consistencyProblems() == [])
    #expect(sideBySide.laidOut(.sideBySide).document.rows == sideBySide.rows)
  }

  @Test func pairsAreTheSameInBothLayouts() {
    let sideBySide = document
    let unified = sideBySide.laidOut(.unified).document
    let pairs = sideBySide.pairedLines(file: 0)
    #expect(pairs.map(\.old) == [6, 7] && pairs.map(\.new) == [6, 7])
    #expect(unified.pairedLines(file: 0).map(\.old) == [6, 7])
    #expect(unified.pairedLines(file: 0).map(\.new) == [6, 7])
    #expect(unified.pairedLines(file: 1).isEmpty)
  }

  @Test func revealingWorksUnified() {
    let unified = document.laidOut(.unified).document
    let revealed = unified.revealing([0: [1..<3, 12..<21]])
    #expect(revealed.layout == .unified)
    #expect(!revealed.rows[revealed.files[0].rows].contains { $0.kind == .collapsed })
    #expect(revealed.consistencyProblems() == [])
  }

  @Test func aRefreshAndAReloadKeepTheLayout() async throws {
    let repo = try await TestRepository()
    let base = (1...40).map { "line \($0)" }
    try repo.write("a.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var edited = base
    edited[9] = "changed 10"
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let repository = try await repo.locate()
    let cache = ContentCache()
    var unified = try await repo.load(cache: cache).laidOut(.unified).document
    unified.generation += 1
    let changed = unified.rows.filter { $0.kind == .change }

    edited[29] = "changed 30"
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let update = try await repo.git.update(from: unified, in: repository, cache: cache)

    #expect(update.document.layout == .unified)
    let rows = update.document.rows.filter { $0.kind == .change }
    #expect(rows.map(\.oldLine) == [10, nil, 30, nil])
    // The first change is the same, so its rows keep their ids.
    #expect(Array(rows.prefix(2).map(\.id)) == changed.map(\.id))
    let contents = try await repo.loadContents(of: update.document)
    #expect(update.document.consistencyProblems(contents: contents) == [])
  }
}

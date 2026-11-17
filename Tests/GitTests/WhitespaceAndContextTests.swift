import Foundation
import Testing

@testable import Git

/// Ignoring whitespace, and revealed lines across a real refresh.
@Suite struct WhitespaceAndContextTests {
  @Test func ignoringWhitespaceKeepsOnlyRealChanges() async throws {
    let repo = try await TestRepository()
    let base = (1...30).map { "  line \($0)" }
    try repo.write("spaces.txt", base.joined(separator: "\n") + "\n")
    try repo.write("mixed.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var reindented = base
    reindented[4] = "    line 5"
    try repo.write("spaces.txt", reindented.joined(separator: "\n") + "\n")
    var mixed = reindented
    mixed[24] = "  line twenty-five"
    try repo.write("mixed.txt", mixed.joined(separator: "\n") + "\n")

    var repository = try await repo.locate()
    repository.ignoresWhitespace = true
    let git = repo.git
    let document = try await repo.expectRepositoryUnchanged {
      try await git.loadDocument(.workingTree, in: repository)
    }
    let contents = try await repo.loadContents(of: document)

    #expect(document.ignoresWhitespace)
    #expect(document.consistencyProblems(contents: contents) == [])
    // A file whose only change is whitespace stays listed, with no hunks.
    let spaces = try #require(document.file("spaces.txt"))
    #expect(spaces.status == .modified)
    #expect(spaces.hunks.isEmpty)
    #expect(document.rows[spaces.rows].allSatisfy { $0.kind != .change })
    // Its new side still rebuilds, from the full patch.
    #expect(document.lines("spaces.txt", .new, in: contents) == reindented)
    // The other file shows only line 25.
    let changed = try #require(document.file("mixed.txt"))
    #expect(changed.hunks.count == 1)
    #expect(document.rows[changed.rows].filter { $0.kind == .change }.map(\.oldLine) == [25])
    #expect(document.lines("mixed.txt", .new, in: contents) == mixed)

    // Without the option, both changes show.
    let full = try await repo.load()
    #expect(!full.ignoresWhitespace)
    #expect(full.file("mixed.txt")?.hunks.count == 2)
    #expect(full.file("spaces.txt")?.hunks.count == 1)
  }

  /// Rename detection runs before `-w` compares lines, so a renamed file pairs the same way in both patches
  /// and keeps its real changes.
  @Test func aRenamedReindentedFileKeepsItsRealChanges() async throws {
    let repo = try await TestRepository()
    let base = (1...30).map { "line \($0)" }
    try repo.write("before.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    try await repo.run("mv", "before.txt", "after.txt")
    // A third of the lines reindented, so the file stays similar enough to be a rename.
    var edited = base.enumerated().map { $0.offset < 10 ? "  " + $0.element : $0.element }
    edited[9] = "  line ten"
    try repo.write("after.txt", edited.joined(separator: "\n") + "\n")
    try await repo.run("add", "-A")

    var repository = try await repo.locate()
    repository.ignoresWhitespace = true
    let document = try await repo.git.loadDocument(.staged, in: repository)
    let renamed = try #require(document.file("after.txt"))
    #expect(renamed.sourcePath == "before.txt")
    #expect(document.rows[renamed.rows].filter { $0.kind == .change }.map(\.oldLine) == [10])
  }

  @Test func revealedLinesSurviveARefresh() async throws {
    let repo = try await TestRepository()
    let base = (1...80).map { "line \($0)" }
    try repo.write("a.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var edited = base
    edited[39] = "changed 40"
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let repository = try await repo.locate()
    let cache = ContentCache()
    let initial = try await repo.load(cache: cache)
    let file = try #require(initial.files.firstIndex { $0.path == "a.txt" })
    var revealed = initial.revealing([file: [1..<11]])
    revealed.generation = initial.generation + 1
    let shownBefore = revealed.rows.filter { $0.kind == .context && ($0.oldLine ?? 0) <= 10 }

    // The agent adds two lines further down, which moves new-side numbers below them.
    edited.insert(contentsOf: ["added a", "added b"], at: 60)
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let update = try await repo.git.update(from: revealed, in: repository, cache: cache)

    let document = update.document
    #expect(document.revealedLines == [file: [1..<11]])
    let shownAfter = document.rows.filter { $0.kind == .context && ($0.oldLine ?? 0) <= 10 }
    #expect(shownAfter.map(\.oldLine) == Array(1...10))
    // The revealed rows are the same rows, so they keep their ids and need no redraw.
    #expect(shownAfter.map(\.id) == shownBefore.map(\.id))
    for index in revealed.rows.indices where revealed.rows[index].kind == .context && (revealed.rows[index].oldLine ?? 0) <= 10 {
      guard case .same = update.mapping.fates[index] else {
        Issue.record("Row \(index) is \(update.mapping.fates[index])")
        continue
      }
    }
    let contents = try await repo.loadContents(of: document)
    #expect(document.consistencyProblems(contents: contents) == [])
  }

  @Test func aRevealedLineThatChangesIsNoLongerRevealed() async throws {
    let repo = try await TestRepository()
    let base = (1...80).map { "line \($0)" }
    try repo.write("a.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var edited = base
    edited[39] = "changed 40"
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let repository = try await repo.locate()
    let cache = ContentCache()
    let initial = try await repo.load(cache: cache)
    let revealed = initial.revealing([0: [1..<11]])

    // A pinned base never moves the old side, so only a commit that moves HEAD can lose a line. Commit an
    // edit to line 5, so the old side's line 5 is replaced.
    var committed = base
    committed[4] = "committed 5"
    try repo.write("a.txt", committed.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    try repo.write("a.txt", edited.enumerated().map { $0.offset == 4 ? "committed 5" : $0.element }.joined(separator: "\n") + "\n")
    let update = try await repo.git.update(from: revealed, in: repository, cache: cache)

    #expect(update.document.revealedLines == [0: [1..<5, 6..<11]])
    let contents = try await repo.loadContents(of: update.document)
    #expect(update.document.consistencyProblems(contents: contents) == [])
  }
}

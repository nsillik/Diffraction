import Foundation
import Testing

@testable import Git

/// Ignoring whitespace, and revealed lines across a real refresh.
/// A small seedable generator, so each case edits the same way every run.
struct SeededRandom {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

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

  // MARK: Hunks without whitespace changes

  /// One file's patch, as `diff-index -p --full-index` prints it.
  func patch(_ hunks: String) throws -> FilePatch {
    let blob = String(repeating: "a", count: 40)
    let text = "diff --git a/a.txt b/a.txt\nindex \(blob)..\(String(repeating: "b", count: 40)) 100644\n--- a/a.txt\n+++ b/a.txt\n\(hunks)"
    return try #require(try PatchParser.parse(Data(text.utf8)).first)
  }

  @Test func reindentedLinesBecomeUnchanged() throws {
    // Lines 4 and 5 are reindented, and line 6 really changes.
    let hunks = IgnoringWhitespace.hunks(
      of: try patch("@@ -1,9 +1,9 @@\n one\n two\n three\n-four\n-five\n-six\n+  four\n+\tfive \n+SIX\n seven\n eight\n nine\n"))
    #expect(hunks.count == 1)
    // Context trimmed to three lines around the one change left.
    #expect(hunks[0].oldStart == 3 && hunks[0].newStart == 3)
    #expect(hunks[0].lines == [.context, .context, .context, .removed, .added, .context, .context, .context])
    #expect(hunks[0].oldCount == 7 && hunks[0].newCount == 7)
  }

  /// With `diff.suppressBlankEmpty`, git prints a blank context line as an empty line.
  @Test func anEmptyLineInAHunkIsBlankContext() throws {
    let hunks = IgnoringWhitespace.hunks(of: try patch("@@ -1,4 +1,4 @@\n one\n\n-two\n+  two\n three\n"))
    #expect(hunks.isEmpty)
    let real = IgnoringWhitespace.hunks(of: try patch("@@ -1,4 +1,4 @@\n one\n\n-two\n+TWO\n three\n"))
    #expect(real.first?.lines == [.context, .context, .removed, .added, .context])
  }

  @Test func blankLinesPrintedEmptyStillHideWhitespaceChanges() async throws {
    let repo = try await TestRepository()
    let base = ["func a() {", "  one", "", "  two", "}", "", "func b() {", "  three", "}"]
    try repo.write("f.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var edited = base
    edited[3] = "    two"
    try repo.write("f.txt", edited.joined(separator: "\n") + "\n")
    try await repo.run("config", "diff.suppressBlankEmpty", "true")
    var repository = try await repo.locate()
    repository.ignoresWhitespace = true
    let document = try await repo.git.loadDocument(.workingTree, in: repository)
    #expect(!document.rows.contains { $0.kind == .change })
    #expect(document.file("f.txt")?.hunks == [])
  }

  @Test func aHunkOfOnlyWhitespaceChangesIsDropped() throws {
    let hunks = IgnoringWhitespace.hunks(of: try patch("@@ -1,3 +1,3 @@\n one\n-two\n+  two\n three\n"))
    #expect(hunks.isEmpty)
  }

  @Test func changesFarApartInOneHunkSplit() throws {
    // Two real changes, at lines 1 and 10, with eight reindented lines between.
    var text = "@@ -1,13 +1,13 @@\n-first\n+FIRST\n"
    text += (2...9).map { "-line \($0)\n" }.joined() + (2...9).map { "+  line \($0)\n" }.joined()
    text += "-tenth\n+TENTH\n eleven\n twelve\n thirteen\n"
    let hunks = IgnoringWhitespace.hunks(of: try patch(text))
    #expect(hunks.map(\.oldStart) == [1, 7])
    #expect(hunks.map(\.oldCount) == [4, 7])
    #expect(hunks[1].lines == [.context, .context, .context, .removed, .added, .context, .context, .context])
  }

  @Test func anInsertionKeepsGitsStartForAnEmptySide() throws {
    // A reindented line, then a real insertion, at the start of a file.
    let hunks = IgnoringWhitespace.hunks(of: try patch("@@ -1,2 +1,3 @@\n-one\n+new\n+ one\n two\n"))
    #expect(hunks.count == 1)
    #expect(hunks[0].lines == [.added, .context, .context])
    #expect(hunks[0].oldStart == 1 && hunks[0].oldCount == 2 && hunks[0].newStart == 1 && hunks[0].newCount == 3)
  }

  /// The hunks match `git diff -w`'s for edits that mix reindenting, changing, inserting, and deleting.
  @Test(arguments: 1...24)
  func hunksMatchGitDiffIgnoringWhitespace(_ seed: UInt64) async throws {
    let repo = try await TestRepository()
    let base = (1...120).map { "line \($0) = value(\($0))" }
    try repo.write("a.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var random = SeededRandom(seed: seed)
    var edited = base
    for _ in 0..<12 {
      let index = Int(random.next() % UInt64(edited.count))
      switch random.next() % 4 {
      case 0: edited[index] = "    " + edited[index].trimmingCharacters(in: .whitespaces)
      case 1: edited[index] = "changed \(random.next() % 1000)"
      case 2: edited.insert("inserted \(random.next() % 1000)", at: index)
      default: edited.remove(at: index)
      }
    }
    try repo.write("a.txt", edited.joined(separator: "\n") + "\n")
    let full = try PatchParser.parse(Data(try await repo.run("diff-index", "-p", "--full-index", "HEAD", "--").utf8))
    let git = try PatchParser.parse(Data(try await repo.run("diff-index", "-p", "-w", "--full-index", "HEAD", "--").utf8))
    let ours = full.first.map(IgnoringWhitespace.hunks(of:)) ?? []
    let theirs = git.first?.hunks ?? []
    func shape(_ hunks: [DiffDocumentBuilder.PatchHunk]) -> [String] {
      hunks.map { "\($0.oldStart),\($0.oldCount) \($0.newStart),\($0.newCount) \($0.lines.map { "\($0.rawValue)" }.joined())" }
    }
    #expect(shape(ours) == shape(theirs))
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

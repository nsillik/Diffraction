import Foundation
import Testing

@testable import Git

extension DiffDocument {
  func file(_ path: String) -> DiffFile? { files.first { $0.path == path } }

  /// A text file's side as lines, read from loaded contents.
  func lines(_ path: String, _ side: DiffSide, in contents: [ObjectID: FileContent]) -> [String]? {
    guard let blob = file(path)?.side(side)?.blob, let content = contents[blob] else { return nil }
    return (0..<content.lineCount).map { content.line($0 + 1) }
  }
}

@Suite struct DocumentLoaderTests {
  @Test func modifiedFileRebuildsTheNewSide() async throws {
    let repo = try await TestRepository()
    let base = (1...40).map { "line \($0)" }
    try repo.write("a.txt", base.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    var changed = base
    changed[2] = "changed 3"
    changed.insert("inserted", at: 30)
    changed.removeLast()
    try repo.write("a.txt", changed.joined(separator: "\n") + "\n")

    let (document, contents) = try await repo.loadChecked()

    let file = try #require(document.file("a.txt"))
    #expect(file.status == .modified)
    #expect(file.old?.lineCount == 40)
    #expect(file.new?.lineCount == 40)
    // Changes at lines 3, 31, and 40, with three lines of context.
    #expect(file.hunks.count == 3)
    #expect(document.lines("a.txt", .new, in: contents) == changed)
    #expect(document.lines("a.txt", .old, in: contents) == base)
    #expect(document.comparison.head == .workingTree)
    // Lines 7–27 collapse. Lines 34–36, between the last two hunks, are too few to collapse.
    #expect(document.rows.map(\.kind).filter { $0 == .collapsed }.count == 1)
    #expect(document.rows[file.rows].filter { $0.kind == .context }.compactMap(\.oldLine).contains(35))
  }

  @Test func addedDeletedAndEmptyFiles() async throws {
    let repo = try await TestRepository()
    try repo.write("deleted.txt", "one\ntwo\n")
    try repo.write("emptied.txt", "content\n")
    try repo.write("empty-deleted.txt", "")
    try await repo.commitAll()
    // Otherwise git pairs the two empty files as a rename.
    try await repo.run("config", "diff.renames", "false")
    try repo.remove("deleted.txt")
    try repo.remove("empty-deleted.txt")
    try repo.write("emptied.txt", "")
    try repo.write("added.txt", "new\n")
    try repo.write("empty-added.txt", "")
    try await repo.run("add", "added.txt", "empty-added.txt")

    let (document, contents) = try await repo.loadChecked()

    #expect(document.file("deleted.txt")?.status == .deleted)
    #expect(document.file("deleted.txt")?.new == nil)
    #expect(document.lines("deleted.txt", .old, in: contents) == ["one", "two"])
    #expect(document.file("added.txt")?.status == .added)
    #expect(document.lines("added.txt", .new, in: contents) == ["new"])
    #expect(document.file("emptied.txt")?.new?.lineCount == 0)
    #expect(document.lines("emptied.txt", .new, in: contents) == [])
    #expect(document.file("empty-added.txt")?.new?.lineCount == 0)
    #expect(document.file("empty-added.txt")?.hunks == [])
    #expect(document.file("empty-deleted.txt")?.status == .deleted)
  }

  @Test func trailingNewlinesCRLFAndLatin1() async throws {
    let repo = try await TestRepository()
    try repo.write("noeol.txt", "a\nb")
    try repo.write("gains-eol.txt", "a\nb")
    try repo.write("crlf.txt", "one\r\ntwo\r\nthree\r\n")
    try repo.write("latin.txt", bytes: Array("caf".utf8) + [0xE9] + [0x0A])
    try await repo.commitAll()
    try repo.write("noeol.txt", "a\nc")
    try repo.write("gains-eol.txt", "a\nb\n")
    try repo.write("crlf.txt", "one\r\nTWO\r\nthree\r\n")
    try repo.write("latin.txt", bytes: Array("caf".utf8) + [0xE9, 0x21] + [0x0A])

    let (document, contents) = try await repo.loadChecked()

    #expect(document.lines("noeol.txt", .new, in: contents) == ["a", "c"])
    #expect(document.lines("gains-eol.txt", .new, in: contents) == ["a", "b"])
    #expect(contents[try #require(document.file("gains-eol.txt")?.new?.blob)]?.endsWithNewline == true)
    #expect(contents[try #require(document.file("noeol.txt")?.new?.blob)]?.endsWithNewline == false)
    #expect(document.lines("crlf.txt", .new, in: contents) == ["one", "TWO", "three"])
    #expect(document.lines("latin.txt", .new, in: contents) == ["café!"])
    #expect(contents[try #require(document.file("latin.txt")?.new?.blob)]?.encoding == .latin1)
  }

  @Test func renamesCopiesAndModes() async throws {
    let repo = try await TestRepository()
    let body = (1...20).map { "shared line \($0)" }.joined(separator: "\n") + "\n"
    try repo.write("old name.txt", body)
    try repo.write("source.txt", body.replacingOccurrences(of: "shared", with: "copied"))
    try repo.write("script.sh", "echo hi\n")
    try repo.write("pure.txt", "unchanged\ncontent\n")
    try await repo.commitAll()
    try await repo.run("config", "diff.renames", "copies")
    try await repo.run("mv", "old name.txt", "new name.txt")
    try repo.write("new name.txt", body + "extra\n")
    try await repo.run("mv", "pure.txt", "moved.txt")
    try repo.write("copy.txt", body.replacingOccurrences(of: "shared", with: "copied"))
    try repo.write("source.txt", body.replacingOccurrences(of: "shared", with: "copied") + "more\n")
    try await repo.run("add", "copy.txt")
    try await repo.run("update-index", "--chmod=+x", "script.sh")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.path + "/script.sh")

    let (document, contents) = try await repo.loadChecked()

    let renamed = try #require(document.file("new name.txt"))
    #expect(renamed.sourcePath == "old name.txt")
    #expect(renamed.old?.path == "old name.txt")
    #expect(document.lines("new name.txt", .new, in: contents)?.last == "extra")
    let pure = try #require(document.file("moved.txt"))
    #expect(pure.status == .renamed(from: "pure.txt", similarity: 100))
    #expect(pure.hunks.isEmpty)
    #expect(pure.old?.blob == pure.new?.blob)
    // A two-line file is shown rather than collapsed.
    #expect(pure.rows.map { document.rows[$0].kind } == [.fileHeader, .context, .context])
    #expect(document.file("copy.txt")?.status == .copied(from: "source.txt", similarity: 100))
    let script = try #require(document.file("script.sh"))
    #expect(script.modeChanged)
    #expect(script.new?.mode == .executable)
    #expect(script.old?.blob != nil)
    #expect(script.rows.map { document.rows[$0].kind } == [.fileHeader, .context])
  }

  @Test func symlinksTypeChangesAndBinaries() async throws {
    let repo = try await TestRepository()
    try repo.write("target-a", "a\n")
    try repo.write("target-b", "b\n")
    try FileManager.default.createSymbolicLink(atPath: repo.path + "/link", withDestinationPath: "target-a")
    try repo.write("becomes-link", "plain\nfile\n")
    try repo.write("image.bin", bytes: [0, 1, 2, 3, 0, 5])
    try await repo.commitAll()
    try repo.remove("link")
    try FileManager.default.createSymbolicLink(atPath: repo.path + "/link", withDestinationPath: "target-b")
    try repo.remove("becomes-link")
    try FileManager.default.createSymbolicLink(atPath: repo.path + "/becomes-link", withDestinationPath: "target-a")
    try repo.write("image.bin", bytes: [0, 1, 2, 3, 0, 6])

    let (document, contents) = try await repo.loadChecked()

    let link = try #require(document.file("link"))
    #expect(link.new?.mode == .symlink)
    #expect(document.lines("link", .new, in: contents) == ["target-b"])
    let typeChange = try #require(document.file("becomes-link"))
    #expect(typeChange.status == .typeChanged)
    #expect(typeChange.old?.mode == .regular && typeChange.new?.mode == .symlink)
    #expect(document.lines("becomes-link", .old, in: contents) == ["plain", "file"])
    #expect(document.lines("becomes-link", .new, in: contents) == ["target-a"])
    #expect(document.files.filter { $0.path == "becomes-link" }.count == 1)
    let binary = try #require(document.file("image.bin"))
    #expect(binary.content == .binary)
    #expect(binary.old?.blob != nil && binary.new?.blob != nil)
  }

  @Test func submodules() async throws {
    let inner = try await TestRepository()
    try inner.write("s.txt", "one\n")
    try await inner.commitAll()
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.run("-c", "protocol.file.allow=always", "submodule", "add", "-q", inner.path, "sub")
    try await repo.commitAll()
    try inner.write("s.txt", "two\n")
    try await inner.commitAll()
    try await repo.run(["-c", "protocol.file.allow=always", "pull", "-q", "origin", "main"], in: repo.path + "/sub")

    let (document, _) = try await repo.loadChecked()

    let submodule = try #require(document.file("sub"))
    #expect(submodule.content == .submodule)
    #expect(submodule.old?.mode == .gitlink)
    #expect(submodule.old?.blob != submodule.new?.blob)
  }

  @Test func quotedAndUnusualPaths() async throws {
    let repo = try await TestRepository()
    let names = ["with space.txt", "é unicode.txt", "tab\there.txt", "quote\"d.txt", "back\\slash.txt"]
    for name in names { try repo.write(name, "old\n") }
    try await repo.commitAll()
    for name in names { try repo.write(name, "new\n") }
    try repo.write("added space.txt", "")
    try await repo.run("add", "added space.txt")

    let (document, contents) = try await repo.loadChecked()

    for name in names {
      #expect(document.lines(name, .new, in: contents) == ["new"], "\(name)")
    }
    #expect(document.file("added space.txt")?.status == .added)
  }

  @Test func statDirtyFilesAreDroppedUnlessChanged() async throws {
    let repo = try await TestRepository()
    try repo.write("same.txt", "same\n")
    try repo.write("changed.txt", "before\n")
    try await repo.commitAll()
    try repo.write("changed.txt", "after\n")
    for name in ["same.txt", "changed.txt"] {
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: repo.path + "/" + name)
    }

    let (document, _) = try await repo.loadChecked()

    #expect(document.files.map(\.path) == ["changed.txt"])
  }

  @Test func largeTrackedFileIsTooLarge() async throws {
    let repo = try await TestRepository()
    let line = String(repeating: "x", count: 99) + "\n"
    try repo.write("big.txt", String(repeating: line, count: 110_000))
    try await repo.commitAll()
    try repo.write("big.txt", "small now\n" + String(repeating: line, count: 110_000))

    let document = try await repo.load()

    guard case let .tooLarge(bytes) = try #require(document.file("big.txt")).content else {
      Issue.record("Expected too large")
      return
    }
    #expect(bytes > DiffLimits.fileBytes)
  }

  @Test func unbornHead() async throws {
    let repo = try await TestRepository()
    try repo.write("first.txt", "one\n")
    try await repo.run("add", "first.txt")

    let (document, contents) = try await repo.loadChecked()

    guard case .emptyTree = document.comparison.base else {
      Issue.record("Expected the empty tree, got \(document.comparison.base)")
      return
    }
    #expect(document.lines("first.txt", .new, in: contents) == ["one"])
  }

  @Test func filesAreInSidebarOrder() async throws {
    let repo = try await TestRepository()
    for name in ["b/z.txt", "a.txt", "file10.txt", "file9.txt", "b/a.txt", "A/x.txt"] { try repo.write(name, "x\n") }

    let document = try await repo.load()

    #expect(document.files.map(\.path) == ["a.txt", "file9.txt", "file10.txt", "A/x.txt", "b/a.txt", "b/z.txt"])
  }

  @Test func honoursDiffAlgorithm() async throws {
    let repo = try await TestRepository()
    try await repo.run("config", "diff.algorithm", "patience")
    try repo.write("a.txt", "a\nb\n")
    try await repo.commitAll()
    try repo.write("a.txt", "a\nc\n")

    let repository = try await repo.locate()
    #expect(repository.diffAlgorithm == "patience")
    _ = try await repo.loadChecked()
  }
}

@Suite struct UntrackedFileTests {
  @Test func untrackedFilesAreAddedAndHashedWithoutWriting() async throws {
    let repo = try await TestRepository()
    try repo.write("tracked.txt", "t\n")
    try repo.write(".gitignore", "*.log\n")
    try await repo.commitAll()
    try repo.write("notes.txt", "first\nsecond\n")
    try repo.write("ignored.log", "x\n")
    try repo.write("data.bin", bytes: [1, 0, 2])
    try repo.write("empty.txt", "")
    try FileManager.default.createSymbolicLink(atPath: repo.path + "/link", withDestinationPath: "tracked.txt")

    let (document, contents) = try await repo.loadChecked()

    #expect(document.files.map(\.path) == ["data.bin", "empty.txt", "link", "notes.txt"])
    let notes = try #require(document.file("notes.txt"))
    #expect(notes.isUntracked)
    #expect(notes.old == nil)
    let hashed = try await repo.run("hash-object", "--no-filters", "notes.txt")
    #expect(notes.new?.blob == ObjectID(hashed))
    #expect(document.lines("notes.txt", .new, in: contents) == ["first", "second"])
    #expect(document.file("data.bin")?.content == .binary)
    #expect(document.file("link")?.new?.mode == .symlink)
    #expect(document.lines("link", .new, in: contents) == ["tracked.txt"])
    let empty = try #require(document.file("empty.txt"))
    let emptyHash = try await repo.run("hash-object", "--no-filters", "empty.txt")
    #expect(empty.new?.blob == ObjectID(emptyHash))
    #expect(empty.new?.lineCount == 0)
    #expect(empty.hunks == [])
    #expect(contents[ObjectID(emptyHash)]?.bytes == [])
  }

  @Test func largeUntrackedFileIsTooLarge() async throws {
    let repo = try await TestRepository()
    try repo.write("big.dat", bytes: [UInt8](repeating: 0x61, count: DiffLimits.fileBytes + 1))

    let document = try await repo.load()

    #expect(document.file("big.dat")?.content == .tooLarge(byteCount: DiffLimits.fileBytes + 1))
    #expect(document.file("big.dat")?.new?.blob == nil)
  }

  @Test func largeUntrackedDirectoriesCollapse() async throws {
    let repo = try await TestRepository()
    try repo.write("tracked/keep.txt", "k\n")
    try await repo.commitAll()
    for index in 0...DiffLimits.untrackedDirectoryFiles { try repo.write("many/f\(index).txt", "\(index)\n") }
    for index in 0..<3 {
      try repo.write("heavy/part\(index).bin", bytes: [UInt8](repeating: 0x62, count: 8 << 20))
    }
    try repo.write("small/one.txt", "1\n")
    try repo.write("small/nested/two.txt", "2\n")
    // A directory that also holds tracked files never collapses.
    for index in 0...DiffLimits.untrackedDirectoryFiles { try repo.write("tracked/u\(index).txt", "\(index)\n") }

    let document = try await repo.load()

    let manyBytes = (0...DiffLimits.untrackedDirectoryFiles).reduce(0) { $0 + "\($1)\n".utf8.count }
    #expect(
      document.file("many")?.content
        == .untrackedDirectory(fileCount: DiffLimits.untrackedDirectoryFiles + 1, byteCount: manyBytes))
    #expect(document.file("heavy")?.content == .untrackedDirectory(fileCount: 3, byteCount: 3 * (8 << 20)))
    #expect(document.file("small/one.txt")?.isUntracked == true)
    #expect(document.file("small/nested/two.txt")?.isUntracked == true)
    #expect(document.files.filter { $0.path.hasPrefix("tracked/u") }.count == DiffLimits.untrackedDirectoryFiles + 1)
    #expect(document.consistencyProblems() == [])
  }

  @Test func stagedComparisonLeavesOutUntrackedFiles() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    try repo.write("a.txt", "staged\n")
    try await repo.run("add", "a.txt")
    try repo.write("a.txt", "working\n")
    try repo.write("untracked.txt", "u\n")

    let (document, contents) = try await repo.loadChecked(.staged)

    #expect(document.comparison.head == .index)
    #expect(document.files.map(\.path) == ["a.txt"])
    #expect(document.lines("a.txt", .new, in: contents) == ["staged"])
  }
}

@Suite struct ComparisonTests {
  /// main: c1 - c2 - c3, and feature branches from c2 with f1.
  func history() async throws -> (TestRepository, [String: String]) {
    let repo = try await TestRepository()
    var ids: [String: String] = [:]
    try repo.write("a.txt", "1\n")
    try await repo.commitAll("c1")
    ids["c1"] = try await repo.run("rev-parse", "HEAD")
    try repo.write("a.txt", "2\n")
    try await repo.commitAll("c2")
    ids["c2"] = try await repo.run("rev-parse", "HEAD")
    try await repo.run("switch", "-q", "-c", "feature")
    try repo.write("f.txt", "feature\n")
    try await repo.commitAll("f1")
    ids["f1"] = try await repo.run("rev-parse", "HEAD")
    try await repo.run("switch", "-q", "main")
    try repo.write("a.txt", "3\n")
    try await repo.commitAll("c3")
    ids["c3"] = try await repo.run("rev-parse", "HEAD")
    return (repo, ids)
  }

  @Test func singleCommitComparesWithItsParent() async throws {
    let (repo, ids) = try await history()

    let (document, contents) = try await repo.loadChecked(.revision("HEAD"))

    #expect(document.comparison.base == .commit(ObjectID(ids["c2"]!)))
    #expect(document.comparison.head == .commit(ObjectID(ids["c3"]!)))
    #expect(document.lines("a.txt", .old, in: contents) == ["2"])
    #expect(document.lines("a.txt", .new, in: contents) == ["3"])
  }

  @Test func rootCommitComparesWithTheEmptyTree() async throws {
    let (repo, ids) = try await history()

    let (document, _) = try await repo.loadChecked(.revision(ids["c1"]!))

    guard case .emptyTree = document.comparison.base else {
      Issue.record("Expected the empty tree")
      return
    }
    #expect(document.file("a.txt")?.status == .added)
  }

  @Test func twoDotRangeComparesTheEnds() async throws {
    let (repo, ids) = try await history()

    let (document, _) = try await repo.loadChecked(.revision("main..feature"))

    #expect(document.comparison.base == .commit(ObjectID(ids["c3"]!)))
    #expect(document.comparison.head == .commit(ObjectID(ids["f1"]!)))
    // From c3 to f1, a.txt goes back to 2, and f.txt appears.
    #expect(document.files.map(\.path) == ["a.txt", "f.txt"])
  }

  @Test func threeDotRangeUsesTheMergeBase() async throws {
    let (repo, ids) = try await history()

    let (document, _) = try await repo.loadChecked(.revision("main...feature"))

    #expect(document.comparison.base == .mergeBase(ObjectID(ids["c2"]!), of: "main", "feature"))
    #expect(document.files.map(\.path) == ["f.txt"])
  }

  @Test func mergeCommitComparesWithItsFirstParent() async throws {
    let (repo, ids) = try await history()
    try await repo.run("merge", "-q", "--no-edit", "feature")

    let (document, _) = try await repo.loadChecked(.revision("HEAD"))

    #expect(document.comparison.base == .commit(ObjectID(ids["c3"]!)))
    #expect(document.files.map(\.path) == ["f.txt"])
  }

  @Test(arguments: ["no-such-branch", "main..nope", "-p", "HEAD~9"])
  func unknownRevisionsFail(revision: String) async throws {
    let (repo, _) = try await history()
    let repository = try await repo.locate()

    await #expect(throws: GitError.self) {
      _ = try await repo.git.loadDocument(.revision(revision), in: repository)
    }
  }

  @Test func pullRequestsAreNotSupportedYet() async throws {
    let (repo, _) = try await history()
    let repository = try await repo.locate()

    await #expect(throws: GitError.unsupportedComparison(.pullRequest(1))) {
      _ = try await repo.git.loadDocument(.pullRequest(1), in: repository)
    }
  }
}

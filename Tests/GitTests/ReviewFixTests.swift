import Foundation
import Testing

@testable import Git

/// Regression tests for the review of pull request 3.
@Suite struct ParserScaleTests {
  static let blob = ObjectID(String(repeating: "a", count: 40))

  func patch(header: String, body: (inout [UInt8]) -> Void) -> [UInt8] {
    var bytes = Array(header.utf8)
    body(&bytes)
    return bytes
  }

  /// A quadratic parser took 126 s on 2.5 million lines. This must stay linear.
  @Test(.timeLimit(.minutes(1))) func parsesAMillionLineHunkQuickly() throws {
    let lines = 1_000_000
    let data = patch(
      header: "diff --git a/big.sql b/big.sql\nnew file mode 100644\nindex \(String(repeating: "0", count: 40))..\(ParserScaleTests.blob)\n--- /dev/null\n+++ b/big.sql\n@@ -0,0 +1,\(lines) @@\n"
    ) { bytes in
      let line = Array("+INSERT INTO t VALUES (1);\n".utf8)
      bytes.reserveCapacity(bytes.count + line.count * lines)
      for _ in 0..<lines { bytes += line }
    }
    let start = ContinuousClock.now
    let files = try PatchParser.parse(data)
    let elapsed = start.duration(to: .now)
    #expect(files.first?.hunks.first?.lines.count == lines)
    // Debug builds parse about a million lines a second here. Quadratic growth would take minutes.
    #expect(elapsed < .seconds(15), "Parsing took \(elapsed)")
  }

  @Test(.timeLimit(.minutes(1))) func parsesManyHunksQuickly() throws {
    let hunks = 100_000
    let data = patch(header: "diff --git a/f b/f\nindex \(ParserScaleTests.blob)..\(ParserScaleTests.blob) 100644\n--- a/f\n+++ b/f\n") { bytes in
      for index in 0..<hunks {
        let line = index * 10 + 1
        bytes += Array("@@ -\(line) +\(line) @@\n-a\n+b\n".utf8)
      }
    }
    let start = ContinuousClock.now
    let files = try PatchParser.parse(data)
    #expect(files.first?.hunks.count == hunks)
    #expect(start.duration(to: .now) < .seconds(15))
  }

  @Test func rejectsMalformedIDsAndAbsurdCounts() {
    let badID = "diff --git a/f b/f\nindex -oops..\(ParserScaleTests.blob) 100644\n"
    #expect(throws: GitError.self) { try PatchParser.parse(Array(badID.utf8)) }
    #expect(PatchParser.parseHunkHeader(ArraySlice("@@ -1,99999999999999999999 +1 @@".utf8)) == nil)
    #expect(ObjectID(validating: String(repeating: "f", count: 40)) != nil)
    #expect(ObjectID(validating: String(repeating: "f", count: 64)) != nil)
    #expect(ObjectID(validating: String(repeating: "F", count: 40)) == nil)
    #expect(ObjectID(validating: "-" + String(repeating: "f", count: 39)) == nil)
    #expect(ObjectID(validating: "abc") == nil)
  }

  /// An "Unmerged path" line ends the current file: header lines after it are ignored.
  @Test func ignoresLinesAfterAnUnmergedPathLine() throws {
    let text = """
      diff --git a/mode.sh b/mode.sh
      old mode 100644
      new mode 100755
      * Unmerged path evil
      index 1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644

      """
    let files = try PatchParser.parse(Array(text.utf8))
    #expect(files.count == 1)
    #expect(files.first?.oldBlob == nil)
    #expect(files.first?.newBlob == nil)
  }

  @Test func patchTextHashesByDigest() {
    let a = PatchText(hunks: Array("@@ -1 +1 @@\n-a\n+b\n".utf8))
    let b = PatchText(hunks: Array("@@ -1 +1 @@\n-a\n+b\n".utf8))
    let c = PatchText(hunks: Array("@@ -1 +1 @@\n-a\n+c\n".utf8))
    #expect(a == b)
    #expect(a.hashValue == b.hashValue)
    #expect(a != c)
  }
}

@Suite struct ConflictTests {
  /// A merge that stops on a conflict in `f2.txt`, with `f1.txt` staged and a mode change on `mode.sh`.
  /// The conflicted name, when given, can try to inject header lines.
  func conflicted(name: String = "f2.txt") async throws -> TestRepository {
    let repo = try await TestRepository()
    try repo.write("f1.txt", "a\n")
    try repo.write(name, "base\n")
    try repo.write("mode.sh", "echo\n")
    try await repo.commitAll()
    try await repo.run("switch", "-q", "-c", "other")
    try repo.write(name, "other\n")
    try await repo.commitAll()
    try await repo.run("switch", "-q", "main")
    try repo.write(name, "mine\n")
    try await repo.commitAll()
    _ = try? await repo.run("merge", "-q", "other")
    try repo.write("f1.txt", "staged\n")
    try await repo.run("add", "f1.txt")
    try await repo.run("update-index", "--chmod=+x", "mode.sh")
    return repo
  }

  @Test func stagedComparisonShowsConflictsAsNotices() async throws {
    let repo = try await conflicted()

    let (document, contents) = try await repo.loadChecked(.staged)

    #expect(document.file("f2.txt")?.content == .unmerged)
    #expect(document.file("f2.txt")?.status == .unmerged)
    #expect(document.lines("f1.txt", .new, in: contents) == ["staged"])
    #expect(document.file("mode.sh")?.modeChanged == true)
  }

  @Test func workingTreeComparisonShowsConflictMarkers() async throws {
    let repo = try await conflicted()

    let (document, contents) = try await repo.loadChecked(.workingTree)

    let lines = try #require(document.lines("f2.txt", .new, in: contents))
    #expect(lines.contains { $0.hasPrefix("<<<<<<<") })
  }

  /// git prints the conflicted name unquoted. A name with a newline must not change another file's ids.
  @Test func conflictedNamesCannotInjectHeaders() async throws {
    let fake = "1111111111111111111111111111111111111111..2222222222222222222222222222222222222222 100644"
    let repo = try await conflicted(name: "evil\nindex \(fake)")

    let (document, _) = try await repo.loadChecked(.staged)

    let mode = try #require(document.file("mode.sh"))
    let real = try await repo.run("rev-parse", "HEAD:mode.sh")
    #expect(mode.old?.blob == ObjectID(real))
    #expect(mode.new?.blob == ObjectID(real))
    #expect(document.file("evil\nindex \(fake)")?.content == .unmerged)
  }
}

@Suite struct IdentityAcrossLoadsTests {
  @Test func documentsContinueTheirPredecessor() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    try repo.write("a.txt", "b\n")
    let first = try await repo.load()
    let second = try await repo.load(.staged, following: first)
    let third = try await repo.load(.workingTree, following: second)

    let generations = [first.generation, second.generation, third.generation]
    #expect(generations == [0, 1, 2])
    #expect(third.rows.allSatisfy { $0.id >= second.nextRowID })
    #expect(Set(first.rows.map(\.id)).isDisjoint(with: third.rows.map(\.id)))
  }

  @Test func sampleContinuesItsPredecessor() async throws {
    let first = SampleDiff.document(following: nil)
    let second = SampleDiff.document(following: first)
    #expect(second.generation == first.generation + 1)
    #expect(second.rows.first?.id == first.nextRowID)
    #expect(second.consistencyProblems() == [])
  }
}

@Suite struct RepositoryLayoutTests {
  @Test func linkedWorktree() async throws {
    let main = try await TestRepository()
    try main.write("a.txt", "one\n")
    try await main.commitAll()
    let linked = try await TestRepository.worktree(of: main)
    try linked.write("a.txt", "two\n")
    try linked.write("new.txt", "new\n")

    let (document, contents) = try await linked.loadChecked()

    // The snapshot covered the worktree's own git directory and the shared one.
    let snapshotted = try await linked.snapshots().count
    #expect(snapshotted == 3)
    #expect(document.lines("a.txt", .new, in: contents) == ["two"])
    #expect(document.file("new.txt")?.isUntracked == true)
  }

  @Test func splitIndexOnlyTouchesTheSharedIndexTimestamp() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()
    try await repo.run("update-index", "--split-index")
    try repo.write("a.txt", "two\n")

    // Reading a split index refreshes its shared file's timestamp, which git offers no way to avoid.
    let (document, _) = try await repo.loadChecked(allowing: { $0.contains("/sharedindex.") })

    #expect(document.files.map(\.path) == ["a.txt"])
  }

  @Test func untrackedCache() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()
    try await repo.run("config", "core.untrackedCache", "true")
    try await repo.run("update-index", "--untracked-cache")
    try repo.write("u.txt", "untracked\n")
    _ = try await repo.run("status", "--porcelain")

    let (document, _) = try await repo.loadChecked()

    #expect(document.file("u.txt")?.isUntracked == true)
  }

  @Test func submoduleWithDirtyContent() async throws {
    let inner = try await TestRepository()
    try inner.write("s.txt", "one\n")
    try await inner.commitAll()
    let repo = try await TestRepository()
    try await repo.run("-c", "protocol.file.allow=always", "submodule", "add", "-q", inner.path, "sub")
    try await repo.commitAll()
    try repo.write("sub/s.txt", "dirty\n")
    try repo.write("sub/untracked.txt", "u\n")
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: repo.path + "/sub/s.txt")

    let (document, _) = try await repo.loadChecked()

    #expect(document.file("sub")?.content == .submodule)
  }

  /// The built-in daemon creates a cookie file under `.git` per query. Loads never ask it.
  @Test func fsmonitorDaemonIsNotUsed() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()
    try await repo.run("config", "core.fsmonitor", "true")
    guard (try? await repo.run("fsmonitor--daemon", "start")) != nil else { return }
    try repo.write("a.txt", "two\n")
    try await Task.sleep(for: .milliseconds(300))

    let result = await Result { try await repo.loadChecked() }
    _ = try? await repo.run("fsmonitor--daemon", "stop")

    let (document, _) = try result.get()
    #expect(document.files.map(\.path) == ["a.txt"])
  }
}

@Suite struct ContentErrorTests {
  @Test func rebuildMismatchIsReported() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\ntwo\n")
    try await repo.commitAll()
    try repo.write("a.txt", "one\nTWO\n")
    let document = try await repo.load()
    var file = try #require(document.file("a.txt"))
    var hunks = try #require(file.patch?.hunks)
    let plus = try #require(hunks.lastIndex(of: UInt8(ascii: "T")))
    hunks[plus] = UInt8(ascii: "X")
    file.patch = PatchText(hunks: hunks)

    await #expect(throws: GitError.rebuildMismatch(path: "a.txt")) {
      try await repo.git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: try await repo.locate(),
        cache: ContentCache())
    }
  }

  @Test func changedUntrackedFileIsReported() async throws {
    let repo = try await TestRepository()
    try repo.write("u.txt", "first\n")
    let document = try await repo.load()
    try repo.write("u.txt", "second\n")
    let file = try #require(document.file("u.txt"))

    await #expect(throws: GitError.contentChanged(path: "u.txt")) {
      try await repo.git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: try await repo.locate(),
        cache: ContentCache())
    }
  }

  @Test func missingBlobIsUnavailable() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "only here\n")
    try await repo.commitAll()
    try repo.write("a.txt", "changed\n")
    try await repo.commitAll()
    let document = try await repo.load(.revision("HEAD"))
    let file = try #require(document.file("a.txt"))
    let blob = try #require(file.old?.blob).rawValue
    try FileManager.default.removeItem(
      atPath: repo.path + "/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")

    await #expect(throws: GitError.contentUnavailable(path: "a.txt")) {
      try await repo.git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .old), in: try await repo.locate(),
        cache: ContentCache())
    }
  }
}

@Suite struct SizeLimitTests {
  @Test func largeFilesNeverReachThePatch() async throws {
    let repo = try await TestRepository()
    let line = String(repeating: "x", count: 99) + "\n"
    try repo.write("big.txt", String(repeating: line, count: 110_000))
    try repo.write("small.txt", "a\n")
    try await repo.commitAll()
    try repo.write("big.txt", "changed\n" + String(repeating: line, count: 110_000))
    try await repo.run("mv", "big.txt", "moved.txt")
    try repo.write("small.txt", "b\n")
    let repository = try await repo.locate()

    let (document, timings) = try await repo.git.loadDocumentWithTimings(.workingTree, in: repository)

    #expect(timings.patchBytes < 1_000)
    guard case .tooLarge = try #require(document.file("moved.txt")).content else {
      Issue.record("Expected too large")
      return
    }
    #expect(document.file("big.txt") == nil)
    #expect(document.file("small.txt")?.hunks.count == 1)
  }

  @Test func untrackedReadsStopAtTheBudget() async throws {
    let repo = try await TestRepository()
    for name in ["a", "b", "c"] { try repo.write(name, String(repeating: "x", count: 99) + "\n") }
    let repository = try await repo.locate()

    let files = await repo.git.untrackedFiles(
      ["a", "b", "c"], in: repository, like: SampleDiff.baseCommit, cache: ContentCache(), budget: 250)

    #expect(files[0].hunks?.count == 1)
    #expect(files[1].hunks?.count == 1)
    #expect(files[2].content == .tooLarge(byteCount: 100))
  }

  @Test func workingTreeReadsAreBounded() throws {
    let path = NSTemporaryDirectory() + "bounded-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try Data(repeating: 0x61, count: 20).write(to: URL(fileURLWithPath: path))

    let read = try #require(Git.readWorkingTreeFile(path, isLink: false, limit: 10))
    #expect(read.bytes == nil)
    #expect(read.size == 11)
  }
}

/// Random trees with hostile names and header-like content, checked against git's own listing, with every
/// rebuilt side checked against its blob id.
@Suite struct PatchPropertyTests {
  struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
  }

  static let names = [
    "new\nline", "tab\there", "quo\"te", "x b/y", " b/lead", "diff --git a b", "@@ -1 +1 @@", "-leading",
    "--output=x", "index 1111111..2222222 100644", "é", "back\\slash", "plain", "dir/nested file",
  ]
  static let lines = [
    "diff --git a/x b/x", "@@ -1 +1 @@", "+++ b/x", "--- a/x", "\\ No newline at end of file",
    "index 1111111..2222222 100644", "Binary files a/x and b/x differ", "", "  indented", "* Unmerged path x",
  ]

  func content(_ random: inout Random) -> String {
    var text = (0..<(1 + random.below(30))).map { _ in
      random.below(3) == 0 ? random.pick(PatchPropertyTests.lines) : "line \(random.below(50))"
    }.joined(separator: "\n")
    if random.below(4) != 0 { text += "\n" }
    return text
  }

  func edit(_ text: String, _ random: inout Random) -> String {
    var lines = text.components(separatedBy: "\n")
    for _ in 0..<(1 + random.below(4)) {
      let index = random.below(lines.count + 1)
      switch random.below(3) {
      case 0: lines.insert(random.pick(PatchPropertyTests.lines), at: index)
      case 1: if index < lines.count { lines.remove(at: index) }
      default: if index < lines.count { lines[index] = "changed \(random.below(100))" }
      }
    }
    return lines.joined(separator: "\n")
  }

  @Test(arguments: [1, 2, 3, 4, 5, 6] as [UInt64])
  func randomTrees(seed: UInt64) async throws {
    var random = Random(state: seed)
    let repo = try await TestRepository()
    var files: [String: String] = [:]
    for (index, name) in PatchPropertyTests.names.enumerated() where random.below(3) != 0 {
      files["\(name) \(index)"] = content(&random)
    }
    for name in files.keys.sorted() { try repo.write(name, files[name]!) }
    try await repo.commitAll()

    for name in files.keys.sorted() {
      let text = files[name]!
      switch random.below(4) {
      case 0: try repo.remove(name)
      case 1:
        try repo.remove(name)
        try repo.write("\(random.pick(PatchPropertyTests.names)) moved \(random.below(1000))", text)
      default: try repo.write(name, edit(text, &random))
      }
    }
    try repo.write("\(random.pick(PatchPropertyTests.names)) added", content(&random))
    try await repo.run("add", "-A")

    let (document, _) = try await repo.loadChecked()

    // Compare with git's own listing of the same comparison.
    let listing = try await repo.git.output(
      ["diff-index", "--cached", "-M", "-z", "--name-status", "HEAD"], in: repo.path)
    var fields = Git.nullSeparated(listing)[...]
    var expected: [String] = []
    while let status = fields.popFirst() {
      if status.hasPrefix("R") || status.hasPrefix("C") {
        let from = fields.popFirst() ?? ""
        expected.append("\(status.prefix(1)) \(from) -> \(fields.popFirst() ?? "")")
      } else {
        expected.append("\(status) \(fields.popFirst() ?? "")")
      }
    }
    let actual = document.files.map { file -> String in
      switch file.status {
      case let .renamed(from, _): "R \(from) -> \(file.path)"
      case let .copied(from, _): "C \(from) -> \(file.path)"
      case .added: "A \(file.path)"
      case .deleted: "D \(file.path)"
      default: "M \(file.path)"
      }
    }
    #expect(actual.sorted() == expected.sorted())
  }
}

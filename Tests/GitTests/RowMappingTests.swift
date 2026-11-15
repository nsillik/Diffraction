import Foundation
import Testing

@testable import Git

/// The row-identity spike's invariants, checked on every refresh.
func mappingProblems(
  previous: DiffDocument,
  update: DocumentUpdate,
  text: (DiffDocument, Int, DiffSide, Int) async throws -> [UInt8]?
) async throws -> [String] {
  let current = update.document
  let mapping = update.mapping
  var problems = current.consistencyProblems()
  if mapping.fates.count != previous.rows.count { problems.append("One fate per previous row") }
  if mapping.fromGeneration != previous.generation || mapping.toGeneration != current.generation {
    problems.append("Generations \(mapping.fromGeneration) to \(mapping.toGeneration)")
  }
  let previousIDs = Set(previous.rows.map(\.id))
  var inherited = Set<RowID>()
  for (index, fate) in mapping.fates.enumerated() {
    guard case let .same(target) = fate else { continue }
    let before = previous.rows[index]
    let after = current.rows[target]
    if after.id != before.id { problems.append("Row \(index) is the same but its id changed") }
    inherited.insert(after.id)
    if before.kind != after.kind || (before.oldLine == nil) != (after.oldLine == nil)
      || (before.newLine == nil) != (after.newLine == nil)
    {
      problems.append("Row \(index) is the same but its shape changed")
    }
    for side in DiffSide.allCases {
      guard before.kind == .context || before.kind == .change,
        let beforeLine = before.line(on: side), let afterLine = after.line(on: side)
      else { continue }
      let beforeText = try await text(previous, before.fileIndex, side, beforeLine)
      let afterText = try await text(current, after.fileIndex, side, afterLine)
      if beforeText != afterText {
        // Bytes, carriage returns included: a CRLF conversion is a change.
        problems.append("Row \(index) is the same but its \(side) bytes changed")
      }
    }
  }
  for row in current.rows where previousIDs.contains(row.id) && !inherited.contains(row.id) {
    problems.append("Row id \(row.id.rawValue) was reused without being the same")
  }
  for row in current.rows where !previousIDs.contains(row.id) && row.id < previous.nextRowID {
    problems.append("Row id \(row.id.rawValue) is new but not past the previous document's ids")
  }
  // Files the refresh did not touch keep every row.
  for file in previous.files {
    guard let after = current.files.first(where: { $0.path == file.path }),
      after.status == file.status, after.old?.blob == file.old?.blob, after.new?.blob == file.new?.blob
    else { continue }
    let index = previous.files.firstIndex { $0.path == file.path }!
    for row in previous.files[index].rows {
      if case .same = mapping.fates[row] { continue }
      problems.append("\(file.path) was untouched, but row \(row) is \(mapping.fates[row])")
    }
  }
  return problems
}

extension TestRepository {
  /// Refreshes `previous`, checks the mapping's invariants, and returns the update.
  func refresh(
    _ previous: DiffDocument,
    cache: ContentCache = ContentCache(),
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> DocumentUpdate {
    let repository = try await locate()
    let update = try await expectRepositoryUnchanged(sourceLocation: sourceLocation) {
      try await git.update(from: previous, in: repository, cache: cache)
    }
    let git = self.git
    let problems = try await mappingProblems(previous: previous, update: update) { document, file, side, line in
      let request = ContentRequest(comparison: document.comparison, file: document.files[file], side: side)
      return try await git.content(request, in: repository, cache: cache).lineBytes(line, keepingCarriageReturn: true).map { $0 }
    }
    #expect(problems == [], sourceLocation: sourceLocation)
    return update
  }
}

extension DocumentUpdate {
  func fates(of path: String, previous: DiffDocument) -> [RowFate] {
    guard let file = previous.file(path) else { return [] }
    return file.rows.map { mapping.fates[$0] }
  }
}

extension RowFate {
  var isSame: Bool { if case .same = self { true } else { false } }
  var isChanged: Bool { if case .changed = self { true } else { false } }
  var isGone: Bool { if case .gone = self { true } else { false } }
}

@Suite struct RowMappingTests {
  /// Two committed files, each then edited in the working tree.
  func repository() async throws -> (TestRepository, DiffDocument) {
    let repo = try await TestRepository()
    try repo.write("a.swift", (1...60).map { "let a\($0) = \($0)" }.joined(separator: "\n") + "\n")
    try repo.write("b.swift", (1...60).map { "let b\($0) = \($0)" }.joined(separator: "\n") + "\n")
    try await repo.commitAll()
    try repo.write("a.swift", aLines().joined(separator: "\n") + "\n")
    try repo.write("b.swift", (1...60).map { $0 == 30 ? "let b30 = 3000" : "let b\($0) = \($0)" }.joined(separator: "\n") + "\n")
    return (repo, try await repo.load())
  }

  /// a.swift with line 30 changed and three lines added after it.
  func aLines() -> [String] {
    var lines = (1...60).map { "let a\($0) = \($0)" }
    lines[29] = "let a30 = 3000"
    lines.insert(contentsOf: ["// added 1", "// added 2", "// added 3"], at: 30)
    return lines
  }

  @Test func insertingAboveKeepsEveryRow() async throws {
    let (repo, previous) = try await repository()
    try repo.write("a.swift", ((1...30).map { "// top \($0)" } + aLines()).joined(separator: "\n") + "\n")

    let update = try await repo.refresh(previous)

    #expect(update.fates(of: "b.swift", previous: previous).allSatisfy { $0.isSame })
    #expect(!update.fates(of: "a.swift", previous: previous).contains { $0.isGone })
    // The hunk's line rows keep their identity even though their new line numbers moved.
    let a = try #require(previous.file("a.swift"))
    for hunk in a.hunks {
      #expect(hunk.rows.allSatisfy { update.mapping.fates[$0].isSame })
    }
  }

  @Test func editingAddedLinesChangesOnlyThem() async throws {
    let (repo, previous) = try await repository()
    var lines = aLines()
    lines[30] = "// edited 1"
    lines[31] = "// edited 2"
    try repo.write("a.swift", lines.joined(separator: "\n") + "\n")

    let update = try await repo.refresh(previous)

    let a = try #require(previous.file("a.swift"))
    let edited = a.rows.filter {
      let row = previous.rows[$0]
      return row.newLine == 31 || row.newLine == 32
    }
    #expect(edited.count == 2)
    for index in a.rows {
      let fate = update.mapping.fates[index]
      #expect(edited.contains(index) ? fate.isChanged : fate.isSame, "row \(index): \(fate)")
    }
  }

  @Test func deletingAddedLinesMakesThemGone() async throws {
    let (repo, previous) = try await repository()
    var lines = aLines()
    lines.removeSubrange(30...32)
    try repo.write("a.swift", lines.joined(separator: "\n") + "\n")

    let update = try await repo.refresh(previous)

    let gone = update.fates(of: "a.swift", previous: previous).filter { $0.isGone }
    #expect(gone.count == 3)
    for fate in gone {
      guard case let .gone(before, after) = fate else { continue }
      #expect(before != nil && after != nil)
    }
  }

  @Test func revertingAFileMakesItsRowsGone() async throws {
    let (repo, previous) = try await repository()
    try await repo.run("checkout", "--", "a.swift")

    let update = try await repo.refresh(previous)

    #expect(update.fates(of: "a.swift", previous: previous).allSatisfy { $0.isGone })
    #expect(update.document.file("a.swift") == nil)
  }

  @Test func deletingBaseLinesTurnsContextIntoRemovedRows() async throws {
    let (repo, previous) = try await repository()
    var lines = aLines()
    lines.removeSubrange(26...27)
    try repo.write("a.swift", lines.joined(separator: "\n") + "\n")

    let update = try await repo.refresh(previous)

    // Base lines never vanish under a pinned base: they become removed rows.
    #expect(!update.fates(of: "a.swift", previous: previous).contains { $0.isGone })
  }

  @Test func renamingAModifiedFileKeepsItsLineRows() async throws {
    let (repo, previous) = try await repository()
    try await repo.run("add", "b.swift")
    try await repo.run("mv", "b.swift", "renamed.swift")

    let update = try await repo.refresh(previous)

    let fates = update.fates(of: "b.swift", previous: previous)
    #expect(fates.first?.isChanged == true)
    #expect(fates.dropFirst().allSatisfy { $0.isSame })
  }

  @Test func untrackedFilesFollowTheirLines() async throws {
    let (repo, _) = try await repository()
    try repo.write("notes.txt", "one\ntwo\nthree\n")
    // The previous version of an untracked file can only come from the cache: the disk has moved on.
    let cache = ContentCache()
    let previous = try await repo.load(cache: cache)
    try repo.write("notes.txt", "zero\none\ntwo\nthree\n")

    let update = try await repo.refresh(previous, cache: cache)

    #expect(update.fates(of: "notes.txt", previous: previous).allSatisfy { $0.isSame })
    #expect(update.document.file("notes.txt")?.new?.lineCount == 4)
  }

  /// Converting lines to CRLF changes their bytes, so their rows are not the same.
  @Test func crlfConversionChangesRows() async throws {
    let (repo, previous) = try await repository()
    try repo.write("a.swift", aLines().joined(separator: "\r\n") + "\r\n")

    let update = try await repo.refresh(previous)

    let a = try #require(previous.files.firstIndex { $0.path == "a.swift" })
    let lineRows = previous.files[a].rows.filter { previous.rows[$0].newLine != nil && previous.rows[$0].kind == .change }
    #expect(!lineRows.isEmpty)
    #expect(lineRows.allSatisfy { !update.mapping.fates[$0].isSame })
  }

  /// The refresher's own copy of untracked files survives the shared cache evicting them.
  @Test func untrackedVersionsSurviveCacheEviction() async throws {
    let (repo, _) = try await repository()
    try repo.write("notes.txt", "one\ntwo\n")
    let loadCache = ContentCache()
    let previous = try await repo.load(cache: loadCache)
    let kept = UntrackedVersions()
    kept.keep(previous, from: loadCache)
    try repo.write("notes.txt", "zero\none\ntwo\n")
    let repository = try await repo.locate()

    let update = try await repo.git.update(
      from: previous, in: repository, cache: ContentCache(byteLimit: 1), untracked: kept)

    #expect(update.fates(of: "notes.txt", previous: previous).allSatisfy { $0.isSame })
    #expect(kept.count == 1)
  }

  @Test func renamingBetweenRefreshesFollowsContent() async throws {
    let (repo, _) = try await repository()
    try repo.write("draft.txt", (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n")
    let previous = try await repo.load()
    try FileManager.default.moveItem(atPath: repo.path + "/draft.txt", toPath: repo.path + "/final.txt")

    let update = try await repo.refresh(previous)

    let draft = try #require(previous.files.firstIndex { $0.path == "draft.txt" })
    let link = try #require(update.mapping.newLinks[draft])
    #expect(link.renamed)
    #expect(update.document.files[link.file].path == "final.txt")
    #expect(update.fates(of: "draft.txt", previous: previous).dropFirst().allSatisfy { $0.isSame })
  }

  @Test func carriesACursorToTheSameLine() async throws {
    let (repo, previous) = try await repository()
    try repo.write("a.swift", ((1...5).map { "// top \($0)" } + aLines()).joined(separator: "\n") + "\n")

    let update = try await repo.refresh(previous)

    let a = try #require(previous.files.firstIndex { $0.path == "a.swift" })
    let row = try #require(previous.files[a].rows.first { previous.rows[$0].newLine == 31 })
    let carried = try #require(
      update.mapping.row(forPreviousRow: row, side: .new, in: previous, current: update.document))
    #expect(update.document.rows[carried].newLine == 36)
  }

  @Test func idsContinueAcrossRefreshes() async throws {
    let (repo, first) = try await repository()
    try repo.write("c.swift", "let c = 1\n")
    let second = try await repo.refresh(first).document
    try repo.write("c.swift", "let c = 2\n")
    let third = try await repo.refresh(second).document

    #expect(third.generation == 2)
    #expect(Set(third.rows.map(\.id)).count == third.rows.count)
    #expect(third.nextRowID > second.nextRowID)
  }
}

/// Replays this repository's own history as working-tree states against a pinned base, checking every
/// refresh, as the row-identity spike did with swift-syntax.
@Suite struct HistoryReplayTests {
  static let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().path

  @Test(.enabled(if: FileManager.default.fileExists(atPath: HistoryReplayTests.sourceRoot + "/.git")))
  func replayRealHistory() async throws {
    let repo = try await TestRepository()
    let source = HistoryReplayTests.sourceRoot
    // Read-only commands in the source checkout: the first-parent history, oldest first.
    let commits = Git.lines(try await repo.git.output(["rev-list", "--first-parent", "--reverse", "HEAD"], in: source))
    // Stop before the vendored grammars, which are 130 MB of generated C.
    var states: [String] = []
    for commit in commits {
      let grammars = try await repo.git.run(["cat-file", "-e", "\(commit):Packages/Grammars/Sources/TSSwift"], in: source)
      if grammars.status == 0 { break }
      states.append(commit)
    }
    try #require(states.count >= 5, "Not enough history to replay")
    let replayed = Array(states.suffix(25))
    try await repo.run("fetch", "-q", "--no-tags", source, replayed.last!)
    try await repo.run("checkout", "-q", "--detach", replayed[0])

    let cache = ContentCache()
    var document = try await repo.load(cache: cache)
    var totals = (same: 0, changed: 0, gone: 0)
    for state in replayed.dropFirst() {
      try await repo.run("read-tree", "-u", "--reset", state)
      let update = try await repo.refresh(document, cache: cache)
      for fate in update.mapping.fates {
        switch fate {
        case .same: totals.same += 1
        case .changed: totals.changed += 1
        case .gone: totals.gone += 1
        }
      }
      document = update.document
    }
    print("REPLAY \(replayed.count - 1) refreshes: \(totals.same) same, \(totals.changed) changed, \(totals.gone) gone")
    #expect(totals.same > 0)
  }
}

/// Replays commit sequences in a scratch clone and times each refresh. Runs only when
/// `DIFFRACTION_REPLAY_REPO` names a clone it may check out in, and `DIFFRACTION_REPLAY_SEQUENCES` names a
/// file of lines `<name> <base> <commit>...`, as in the row-identity spike's `results/sequences.txt`.
/// Pass them to `xcodebuild` with a `TEST_RUNNER_` prefix.
@Suite struct HistoryReplayBenchmark {
  static let environment = ProcessInfo.processInfo.environment

  @Test(.enabled(if: HistoryReplayBenchmark.environment["DIFFRACTION_REPLAY_REPO"] != nil, "Set DIFFRACTION_REPLAY_REPO"))
  func replaySequences() async throws {
    let path = try #require(HistoryReplayBenchmark.environment["DIFFRACTION_REPLAY_REPO"])
    let sequences = try String(
      contentsOfFile: try #require(HistoryReplayBenchmark.environment["DIFFRACTION_REPLAY_SEQUENCES"]), encoding: .utf8)
    let git = Git(executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin", lfsPointerFilter: TestRepository.cliPath)
    var refreshes = 0
    var rows = 0
    var problems: [String] = []
    var durations: [(lines: Int, duration: Duration)] = []
    for line in sequences.split(separator: "\n") {
      let fields = line.split(separator: " ").map(String.init)
      guard fields.count > 2 else { continue }
      _ = try await git.output(["checkout", "-q", "-f", "--detach", fields[1]], in: path)
      _ = try await git.output(["read-tree", "-u", "--reset", fields[2]], in: path)
      let repository = try await git.locateRepository(at: path)
      let cache = ContentCache()
      var document = try await git.loadDocument(.workingTree, in: repository, cache: cache)
      for state in fields.dropFirst(3) {
        _ = try await git.output(["read-tree", "-u", "--reset", state], in: path)
        let start = ContinuousClock.now
        let update = try await git.update(from: document, in: repository, cache: cache)
        durations.append((update.document.lineRowCount, start.duration(to: .now)))
        problems += try await mappingProblems(previous: document, update: update) { doc, file, side, line in
          let request = ContentRequest(comparison: doc.comparison, file: doc.files[file], side: side)
          return try await git.content(request, in: repository, cache: cache).lineBytes(line, keepingCarriageReturn: true).map { $0 }
        }.map { "\(fields[0]) \(state.prefix(8)): \($0)" }
        refreshes += 1
        rows += document.rows.count
        document = update.document
      }
    }
    let sorted = durations.sorted { $0.duration < $1.duration }
    let median = sorted.isEmpty ? .zero : sorted[sorted.count / 2].duration
    let largest = durations.max { $0.lines < $1.lines }
    print("REPLAY-BENCH \(refreshes) refreshes over \(rows) previous rows, \(problems.count) problems; median refresh \(median); largest \(largest.map { "\($0.lines) lines in \($0.duration)" } ?? "none")")
    for problem in problems.prefix(20) { print("REPLAY-PROBLEM \(problem)") }
    #expect(problems.isEmpty)
  }
}

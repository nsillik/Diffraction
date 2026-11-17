import Dependencies
import Foundation
import Testing

@testable import Git

@Suite struct SampleDiffTests {
  let document = SampleDiff.document

  @Test func isConsistent() {
    #expect(document.consistencyProblems(contents: SampleDiff.contents) == [])
  }

  @Test func listsEveryKindOfFile() throws {
    let files = Dictionary(uniqueKeysWithValues: document.files.map { ($0.path, $0) })
    #expect(files.count == 11)
    #expect(files["README.md"]?.status == .modified)
    #expect(files["Sources/Store/PriceFormatter.swift"]?.status == .renamed(from: "Sources/Store/Formatter.swift", similarity: 65))
    #expect(files["Sources/Store/PriceFormatter.swift"]?.sourcePath == "Sources/Store/Formatter.swift")
    #expect(files["Sources/Store/Discount.swift"]?.status == .added)
    #expect(files["Sources/Store/Legacy.swift"]?.status == .deleted)
    #expect(files["Notes/todo.txt"]?.isUntracked == true)
    #expect(files["logo.png"]?.content == .binary)
    #expect(files["Exports/catalog.json"]?.content == .tooLarge(byteCount: 14_680_064))
    #expect(files["Exports/images"]?.content == .untrackedDirectory(fileCount: 2_431, byteCount: 48_213_504))

    let script = try #require(files["scripts/build.sh"])
    #expect(script.modeChanged)
    #expect(script.old?.mode == .regular && script.new?.mode == .executable)
    #expect(script.hunks.isEmpty)
    // A mode-only change shows the whole unchanged file, here as context rows because it has three lines.
    #expect(script.rows.map { document.rows[$0].kind } == [.fileHeader, .context, .context, .context])
  }

  @Test func longFileHasCollapsedGaps() throws {
    let index = try #require(document.files.firstIndex { $0.path == "Sources/Store/Catalog.swift" })
    let catalog = document.files[index]
    #expect((catalog.old?.lineCount ?? 0) > 1_000)
    #expect(catalog.hunks.count == 3)
    let collapsed = catalog.rows.filter { document.rows[$0].kind == .collapsed }
    let hidden = collapsed.map { document.hiddenLines(collapsedRow: $0).old?.count ?? 0 }
    // The fourth region, of three lines, is shown rather than collapsed.
    #expect(hidden.count == 3, "\(hidden)")
    #expect(hidden.allSatisfy { $0 >= DiffDocument.shortestCollapsedRegion })
    #expect(hidden.reduce(0, +) > 1_000)
  }

  /// The new sides are rebuilt from the base plus the patch, and must match the blob ids git reported.
  @Test func rebuiltSidesMatchGitBlobIDs() {
    for patch in FixturePatch.parse(SampleDiff.patch) where !patch.isBinary {
      let file = document.files.first { $0.path == patch.path }
      if let blob = patch.oldBlob { #expect(file?.old?.blob == blob, "\(patch.path) old side") }
      if let blob = patch.newBlob { #expect(file?.new?.blob == blob, "\(patch.path) new side") }
      for side in DiffSide.allCases {
        guard let blob = file?.side(side)?.blob else { continue }
        let content = SampleDiff.contents[blob]
        #expect(content.map { SampleDiff.blobID($0.bytes) } == blob, "\(patch.path) \(side) content")
        #expect(content?.lineCount == file?.side(side)?.lineCount)
      }
    }
  }

  @Test func findsRowsByLine() throws {
    let fileIndex = try #require(document.files.firstIndex { $0.path == "Sources/Store/Cart.swift" })
    let cart = document.files[fileIndex]
    // Line 1 is hidden before the first hunk.
    let first = try #require(document.rowIndex(fileIndex: fileIndex, side: .old, line: 1))
    #expect(document.rows[first].kind == .collapsed)
    // Every line row is found by its own lines.
    for index in cart.rows where document.rows[index].kind == .change || document.rows[index].kind == .context {
      for side in DiffSide.allCases {
        if let line = document.rows[index].line(on: side) {
          #expect(document.rowIndex(fileIndex: fileIndex, side: side, line: line) == index)
        }
      }
    }
    #expect(document.rowIndex(fileIndex: fileIndex, side: .new, line: 10_000) == nil)
  }

  @Test func rowsStaySmall() {
    #expect(MemoryLayout<DiffRow>.stride == 20)
  }

  @Test func previewClientServesTheSample() async throws {
    let repository = Repository(
      topLevel: "/tmp/sample", gitDirectory: "/tmp/sample/.git", commonDirectory: "/tmp/sample/.git",
      head: .branch("main", commit: SampleDiff.baseCommit.rawValue), disablesFSMonitor: true)
    let client = DiffClient.sample
    let document = try await client.document(repository, .workingTree, nil)
    let file = try #require(document.files.first { $0.path == "Sources/Store/Discount.swift" })
    let content = try await client.content(
      repository, ContentRequest(comparison: document.comparison, file: file, side: .new))
    #expect(content.line(1) == "import Foundation")
    await #expect(throws: DiffClientError.noContent(path: file.path, side: .old)) {
      try await client.content(repository, ContentRequest(comparison: document.comparison, file: file, side: .old))
    }
  }
}

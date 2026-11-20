import Foundation
import Testing

@testable import AgentInterface
@testable import Git

/// An agent reads what a Git LFS file is, not its pointer text (issue #71).
@Suite struct LFSReportTests {
  static let old = LFSPointer(oid: String(repeating: "a", count: 64), size: 10_240)!
  static let new = LFSPointer(oid: String(repeating: "b", count: 64), size: 12_288)!

  static func file(_ path: String, old: LFSPointer?, new: LFSPointer?) -> DiffFile {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(
        comparison: .workingTree, base: .commit(ObjectID(String(repeating: "c", count: 40))), head: .workingTree))
    builder.appendFile(
      status: old == nil ? .added : new == nil ? .deleted : .modified,
      old: old.map { _ in FileSide(path: path, mode: .regular, blob: ObjectID(String(repeating: "1", count: 40))) },
      new: new.map { _ in FileSide(path: path, mode: .regular, blob: ObjectID(String(repeating: "2", count: 40))) },
      content: .lfs(old: old, new: new))
    return builder.build().files[0]
  }

  @Test func anLFSFileIsDescribed() {
    #expect(
      CodeContext.describe(Self.file("Snapshots/button.png", old: Self.old, new: Self.new))
        == "A PNG image stored in Git LFS, 12 KB (sha256 bbbbbbb), was 10 KB (sha256 aaaaaaa).")
    #expect(
      CodeContext.describe(Self.file("data.bin", old: nil, new: Self.new))
        == "A file stored in Git LFS, 12 KB (sha256 bbbbbbb), added.")
    #expect(
      CodeContext.describe(Self.file("Snapshots/gone.png", old: Self.old, new: nil))
        == "A PNG image stored in Git LFS, deleted, was 10 KB (sha256 aaaaaaa).")
  }

  @Test func theDescriptionIsRendered() {
    let report = ThreadReport(
      id: "c1", scope: "file", path: "Snapshots/button.png", side: nil, lines: nil, status: "open",
      comment: "The shadow is gone.", quotedLines: nil, codeNow: nil, diffContext: nil,
      file: "A PNG image stored in Git LFS, 12 KB (sha256 bbbbbbb).", replies: [], latestFrom: "user")
    #expect(Render.thread(report).contains("\nA PNG image stored in Git LFS, 12 KB (sha256 bbbbbbb).\n"))
  }
}

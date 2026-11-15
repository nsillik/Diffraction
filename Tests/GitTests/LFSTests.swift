import Foundation
import Testing

@testable import Git

/// Working-tree comparisons must not write into `.git/lfs`, which the real LFS filter does
/// (see docs/tech-stack.md, "Running git").
@Suite struct LFSTests {
  static let gitLFS = ["/opt/homebrew/bin/git-lfs", "/usr/local/bin/git-lfs"].first {
    FileManager.default.isExecutableFile(atPath: $0)
  }

  /// A repository with `big.bin` committed as an LFS pointer, then modified in the working tree.
  func repositoryWithModifiedLFSFile(filter: String) async throws -> TestRepository {
    let cli = try #require(TestRepository.cliPath, "The scheme builds the CLI next to the test bundles")
    let repo = try await TestRepository()
    try repo.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
    try repo.write("big.bin", bytes: [UInt8](repeating: 7, count: 50_000))
    // Commit through the pointer filter, so nothing reaches .git/lfs while setting up.
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["add", "-A"])
    try await repo.run("commit", "-q", "-m", "lfs")
    try await repo.run("config", "filter.lfs.process", filter)
    try await repo.run("config", "filter.lfs.required", "true")
    try repo.write("big.bin", bytes: [UInt8](repeating: 8, count: 60_000))
    return repo
  }

  @Test func pointerFilterShowsThePointerDiffAndWritesNothing() async throws {
    // A stand-in for git-lfs that leaves a mark if git ever runs it.
    let marker = NSTemporaryDirectory() + "lfs-ran-\(UUID().uuidString)"
    let repo = try await repositoryWithModifiedLFSFile(filter: "touch '\(marker)'; exit 1")

    let (document, contents) = try await repo.loadChecked()

    #expect(!FileManager.default.fileExists(atPath: marker))
    let file = try #require(document.file("big.bin"))
    let old = try #require(document.lines("big.bin", .old, in: contents))
    let new = try #require(document.lines("big.bin", .new, in: contents))
    #expect(old.first == "version https://git-lfs.github.com/spec/v1")
    #expect(old.last == "size 50000")
    #expect(new.last == "size 60000")
    #expect(file.hunks.count == 1)

    // The sidebar's listing also hashes stat-dirty files through filters.
    let repository = try await repo.locate()
    let changed = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }
    #expect(changed.map(\.path) == ["big.bin"])
    #expect(!FileManager.default.fileExists(atPath: marker))
  }

  @Test(.enabled(if: LFSTests.gitLFS != nil, "git-lfs is not installed"))
  func realGitLFSWouldWriteButTheLoadDoesNot() async throws {
    let gitLFS = try #require(LFSTests.gitLFS)
    let repo = try await repositoryWithModifiedLFSFile(filter: "'\(gitLFS)' filter-process")
    let objects = repo.path + "/.git/lfs/objects"
    func storedObjects() -> Int {
      (FileManager.default.enumerator(atPath: objects)?.allObjects as? [String])?.filter { $0.count > 60 }.count ?? 0
    }
    #expect(storedObjects() == 0)

    let (document, contents) = try await repo.loadChecked()

    #expect(storedObjects() == 0)
    // Our pointer matches the one git-lfs makes.
    let pointer = try await repo.run("cat-file", "blob", "HEAD:big.bin")
    #expect(document.lines("big.bin", .old, in: contents)?.joined(separator: "\n") == pointer)

    // Proof that the check works: plain `diff-index -p` through the real filter does write.
    _ = try await repo.run("diff-index", "-p", "HEAD")
    #expect(storedObjects() == 1)
  }

  @Test func pointerFilterPassesExistingPointersThrough() {
    var builder = LFSPointerFilter.PointerBuilder()
    let pointer = Array("version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 3\n".utf8)
    builder.append(pointer)
    #expect(builder.finish() == pointer)

    var content = LFSPointerFilter.PointerBuilder()
    content.append(Array("abc".utf8))
    #expect(
      String(decoding: content.finish(), as: UTF8.self)
        == "version https://git-lfs.github.com/spec/v1\n"
        + "oid sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\nsize 3\n")
  }
}

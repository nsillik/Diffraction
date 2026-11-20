import CryptoKit
import Foundation
import Testing

@testable import Git

/// Files in Git LFS show by their content, read without writing anything (issue #71; see docs/tech-stack.md,
/// "Git LFS"). The repositories are built through Diffraction's pointer filter, so nothing reaches `.git/lfs`
/// unless a test writes a store object itself, as `git lfs fetch` would.
@Suite(.timeLimit(.minutes(1))) struct LFSImageTests {
  static let old = [UInt8](repeating: 1, count: 3_000)
  static let new = [UInt8](repeating: 2, count: 4_000)
  static let third = [UInt8](repeating: 3, count: 5_000)

  static func pointer(_ bytes: [UInt8]) -> LFSPointer {
    let oid = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return LFSPointer(oid: oid, size: bytes.count)!
  }

  /// A repository with `Snapshots/button.png` committed in LFS as `old`, whose LFS filter would fail if git
  /// ever ran it, as git-lfs would write if it ran.
  func repository() async throws -> TestRepository {
    let cli = try #require(TestRepository.cliPath, "The scheme builds the CLI next to the test bundles")
    let repo = try await TestRepository()
    try repo.write(".gitattributes", "*.png filter=lfs diff=lfs merge=lfs -text\n*.bin filter=lfs diff=lfs merge=lfs -text\n")
    try repo.write("Snapshots/button.png", bytes: Self.old)
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["add", "-A"])
    try await repo.run("commit", "-q", "-m", "lfs")
    try await repo.run("config", "filter.lfs.process", "exit 1")
    try await repo.run("config", "filter.lfs.required", "true")
    return repo
  }

  /// Puts content in a store folder, as `git lfs fetch` would in `.git/lfs/objects`.
  func store(_ bytes: [UInt8], in directory: String, of repo: TestRepository) throws {
    let path = LFSStore.path(of: Self.pointer(bytes), in: repo.path + "/" + directory)
    try FileManager.default.createDirectory(
      atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(bytes).write(to: URL(fileURLWithPath: path))
  }

  func bytes(_ file: DiffFile, _ side: DiffSide, _ document: DiffDocument, in repo: TestRepository) async throws -> Data {
    let repository = try await repo.locate()
    return try await repo.expectRepositoryUnchanged {
      try await repo.git.imageBytes(ContentRequest(comparison: document.comparison, file: file, side: side), in: repository)
    }
  }

  @Test func aPointerIsRecognisedOnlyWhenItIsOne() {
    let pointer = Self.pointer(Self.old)
    #expect(LFSPointer.parse(pointer.bytes) == pointer)
    let withExtension = Array(
      "version https://git-lfs.github.com/spec/v1\next-0-foo sha256:\(pointer.oid)\noid sha256:\(pointer.oid)\nsize 3000\n".utf8)
    #expect(LFSPointer.parse(withExtension) == pointer)
    #expect(LFSPointer.parse(Array("version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 3\n".utf8)) == nil)
    #expect(LFSPointer.parse(Array("version https://git-lfs.github.com/spec/v1\nsize 3\n".utf8)) == nil)
    #expect(LFSPointer.parse(Array("hello\n".utf8)) == nil)
    #expect(LFSPointer.parse(pointer.bytes + Array(repeating: UInt8(ascii: "\n"), count: 1_100)) == nil)
  }

  /// A modified image in LFS, in the working tree: the old side from the local store, the new from disk.
  @Test func aModifiedLFSImageShowsItsContent() async throws {
    let repo = try await repository()
    try store(Self.old, in: ".git/lfs/objects", of: repo)
    try repo.write("Snapshots/button.png", bytes: Self.new)

    let (document, _) = try await repo.loadChecked()

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(file.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    #expect(file.imageFormat == .png)
    #expect(try await bytes(file, .old, document, in: repo) == Data(Self.old))
    #expect(try await bytes(file, .new, document, in: repo) == Data(Self.new))
  }

  /// Staged, the new side is read from the store, or else from the working tree if it is that content.
  @Test func aStagedLFSImageShowsItsContent() async throws {
    let repo = try await repository()
    let cli = try #require(TestRepository.cliPath)
    try store(Self.old, in: ".git/lfs/objects", of: repo)
    try repo.write("Snapshots/button.png", bytes: Self.new)
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["add", "-A"])

    let (document, _) = try await repo.loadChecked(.staged)

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(file.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    #expect(try await bytes(file, .new, document, in: repo) == Data(Self.new))
  }

  /// Between two commits, both sides come from the store, whatever the working tree holds now.
  @Test func anLFSImageBetweenCommitsShowsItsContent() async throws {
    let repo = try await repository()
    let cli = try #require(TestRepository.cliPath)
    try repo.write("Snapshots/button.png", bytes: Self.new)
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["commit", "-q", "-am", "new"])
    try store(Self.old, in: ".git/lfs/objects", of: repo)
    try store(Self.new, in: ".git/lfs/objects", of: repo)
    try repo.write("Snapshots/button.png", bytes: Self.third)

    let (document, _) = try await repo.loadChecked(.revision("HEAD~1..HEAD"))

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(try await bytes(file, .old, document, in: repo) == Data(Self.old))
    #expect(try await bytes(file, .new, document, in: repo) == Data(Self.new))
  }

  @Test func addedAndDeletedLFSImagesHaveOneSide() async throws {
    let repo = try await repository()
    try store(Self.old, in: ".git/lfs/objects", of: repo)
    try repo.write("Snapshots/added.png", bytes: Self.new)
    try await repo.run("add", "-N", "Snapshots/added.png")
    try FileManager.default.removeItem(atPath: repo.path + "/Snapshots/button.png")

    let (document, _) = try await repo.loadChecked()

    let added = try #require(document.file("Snapshots/added.png"))
    #expect(added.content == .lfs(old: nil, new: Self.pointer(Self.new)))
    #expect(try await bytes(added, .new, document, in: repo) == Data(Self.new))
    let deleted = try #require(document.file("Snapshots/button.png"))
    #expect(deleted.content == .lfs(old: Self.pointer(Self.old), new: nil))
    #expect(try await bytes(deleted, .old, document, in: repo) == Data(Self.old))
  }

  /// An old version that is not in the local store says so, with the command to fetch it, and the new side
  /// still loads.
  @Test func aVersionNotDownloadedSaysHowToGetIt() async throws {
    let repo = try await repository()
    try repo.write("Snapshots/button.png", bytes: Self.new)

    let (document, _) = try await repo.loadChecked()

    let file = try #require(document.file("Snapshots/button.png"))
    await #expect(throws: LFSError.notDownloaded(path: "Snapshots/button.png", pointer: Self.pointer(Self.old))) {
      try await bytes(file, .old, document, in: repo)
    }
    let message = LFSError.notDownloaded(path: "Snapshots/button.png", pointer: Self.pointer(Self.old)).errorDescription
    #expect(message?.contains("git lfs pull --include=Snapshots/button.png") == true)
    #expect(message?.contains("sha256 \(Self.pointer(Self.old).shortOID)") == true)
    #expect(try await bytes(file, .new, document, in: repo) == Data(Self.new))
  }

  /// A store whose content does not match its oid, such as a truncated download, is not used.
  @Test func aStoreObjectMustMatchItsOid() async throws {
    let repo = try await repository()
    let path = LFSStore.path(of: Self.pointer(Self.old), in: repo.path + "/.git/lfs/objects")
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(Self.third.prefix(Self.old.count)).write(to: URL(fileURLWithPath: path))
    try repo.write("Snapshots/button.png", bytes: Self.new)

    let (document, _) = try await repo.loadChecked()

    let file = try #require(document.file("Snapshots/button.png"))
    await #expect(throws: LFSError.self) { try await bytes(file, .old, document, in: repo) }
  }

  /// `lfs.storage` moves the store, relative to the git directory.
  @Test func lfsStorageMovesTheStore() async throws {
    let repo = try await repository()
    try await repo.run("config", "lfs.storage", "elsewhere")
    try store(Self.old, in: ".git/elsewhere/objects", of: repo)
    try repo.write("Snapshots/button.png", bytes: Self.new)

    let (document, _) = try await repo.loadChecked()

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(try await bytes(file, .old, document, in: repo) == Data(Self.old))
  }

  /// A linked worktree reads the store in the repository's common git directory.
  @Test func aLinkedWorktreeReadsTheCommonStore() async throws {
    let repo = try await repository()
    try store(Self.old, in: ".git/lfs/objects", of: repo)
    let worktree = repo.root.appendingPathComponent("linked").path
    try await repo.run(["-c", "filter.lfs.process=", "-c", "filter.lfs.smudge=cat", "-c", "filter.lfs.required=false",
      "worktree", "add", "-q", worktree])
    try Data(Self.new).write(to: URL(fileURLWithPath: worktree + "/Snapshots/button.png"))
    let repository = try await repo.git.locateRepository(at: worktree)

    let document = try await repo.expectRepositoryUnchanged {
      try await repo.git.loadDocument(.workingTree, in: repository)
    }

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(file.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    let old = try await repo.git.imageBytes(ContentRequest(comparison: document.comparison, file: file, side: .old), in: repository)
    #expect(old == Data(Self.old))
  }

  /// When smudging was skipped, the working file is the pointer itself, and its content is read from the store.
  @Test func aPointerOnDiskIsReadFromTheStore() async throws {
    let repo = try await repository()
    try store(Self.new, in: ".git/lfs/objects", of: repo)
    try repo.write("Snapshots/button.png", bytes: Self.pointer(Self.new).bytes)

    let (document, _) = try await repo.loadChecked()

    let file = try #require(document.file("Snapshots/button.png"))
    #expect(file.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    #expect(try await bytes(file, .new, document, in: repo) == Data(Self.new))
  }

  /// A working file rewritten after the diff was made is reported as changed, not shown as the wrong image.
  @Test func aWorkingFileChangedSinceIsReported() async throws {
    let repo = try await repository()
    try repo.write("Snapshots/button.png", bytes: Self.new)
    let (document, _) = try await repo.loadChecked()
    try repo.write("Snapshots/button.png", bytes: Self.third)

    let file = try #require(document.file("Snapshots/button.png"))
    await #expect(throws: GitError.contentChanged(path: "Snapshots/button.png")) {
      try await bytes(file, .new, document, in: repo)
    }
  }

  /// A review's copy is read before the local store, so a round's image survives the store being pruned.
  @Test func aReviewCopyIsReadFirst() async throws {
    let repo = try await repository()
    try repo.write("Snapshots/button.png", bytes: Self.new)
    let (document, _) = try await repo.loadChecked()
    let copies = repo.root.appendingPathComponent("review/lfs/objects").path
    let path = LFSStore.path(of: Self.pointer(Self.old), in: copies)
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(Self.old).write(to: URL(fileURLWithPath: path))
    var repository = try await repo.locate()
    repository.lfsObjectDirectories = [copies]

    let file = try #require(document.file("Snapshots/button.png"))
    let old = try await repo.git.imageBytes(ContentRequest(comparison: document.comparison, file: file, side: .old), in: repository)
    #expect(old == Data(Self.old))
    // Its review object folder's sibling counts too, as the changes since a round read it.
    var reading = try await repo.locate()
    reading.objectDirectories = [repo.root.appendingPathComponent("review/objects").path]
    let viaObjects = try await repo.git.imageBytes(
      ContentRequest(comparison: document.comparison, file: file, side: .old), in: reading)
    #expect(viaObjects == Data(Self.old))
  }

  /// A file in LFS that is not an image is an LFS file too, and a text file that only looks like a pointer,
  /// without `filter=lfs`, stays text.
  @Test func otherLFSFilesAndLookalikes() async throws {
    let repo = try await repository()
    let cli = try #require(TestRepository.cliPath)
    try repo.write("data.bin", bytes: Self.old)
    try repo.write("notes.txt", String(decoding: Self.pointer(Self.old).bytes, as: UTF8.self))
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["add", "-A"])
    try await repo.run(LFSPointerFilter.gitConfiguration(executable: cli) + ["commit", "-q", "-m", "more"])
    try repo.write("data.bin", bytes: Self.new)
    try repo.write("notes.txt", String(decoding: Self.pointer(Self.new).bytes, as: UTF8.self))

    let (document, _) = try await repo.loadChecked()

    let data = try #require(document.file("data.bin"))
    #expect(data.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    #expect(data.imageFormat == nil)
    #expect(document.file("notes.txt")?.hunks.isEmpty == false)
  }
}

import CryptoKit
import Darwin
import Foundation
import Git
import Testing

@testable import ReviewStore

/// A round keeps a Git LFS image: its pointer as the blob, and its content beside the review's objects, so the
/// changes since the round can show it after the working file changes and the local store is pruned (issue #71).
@Suite(.timeLimit(.minutes(1))) struct LFSSnapshotTests {
  let root: URL
  let repositoryPath: String
  let objects: URL
  let git: Git
  static let old = [UInt8](repeating: 1, count: 3_000)
  static let new = [UInt8](repeating: 2, count: 4_000)

  /// The CLI that serves the pointer filter, built next to the test bundles.
  static let cliPath: String? = {
    let path = Bundle.allBundles.map(\.bundleURL).first { $0.pathExtension == "xctest" }?
      .deletingLastPathComponent().appendingPathComponent("diffraction").path
    return path.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
  }()

  init() throws {
    let base = temporaryFolder("LFSSnapshotTests")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let resolved = try #require(realpath(base.path, nil))
    defer { free(resolved) }
    root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    repositoryPath = root.appendingPathComponent("repo").path
    objects = root.appendingPathComponent("store/objects/repo-1/1/objects", isDirectory: true)
    try FileManager.default.createDirectory(atPath: repositoryPath, withIntermediateDirectories: true)
    git = Git(
      executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin",
      additionalEnvironment: [
        "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@example.com",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@example.com",
      ],
      lfsPointerFilter: Self.cliPath)
  }

  static func pointer(_ bytes: [UInt8]) -> LFSPointer {
    LFSPointer(oid: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), size: bytes.count)!
  }

  @discardableResult
  func run(_ arguments: [String]) async throws -> String {
    String(decoding: try await git.output(arguments, in: repositoryPath), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Every file under the repository's `.git/lfs` and `.git/refs`, with its size.
  func lfsAndRefs() -> [String: Int] {
    var result: [String: Int] = [:]
    for folder in ["/.git/lfs", "/.git/refs"] {
      let base = repositoryPath + folder
      for case let path as String in FileManager.default.enumerator(atPath: base)?.allObjects ?? [] {
        result[folder + "/" + path] = (try? FileManager.default.attributesOfItem(atPath: base + "/" + path)[.size] as? Int) ?? -1
      }
    }
    return result
  }

  @Test func aRoundKeepsAnLFSImage() async throws {
    let cli = try #require(Self.cliPath, "The scheme builds the CLI next to the test bundles")
    try await run(["init", "-q", "-b", "main"])
    try Data("*.png filter=lfs diff=lfs merge=lfs -text\n".utf8).write(to: URL(fileURLWithPath: repositoryPath + "/.gitattributes"))
    let image = repositoryPath + "/button.png"
    try Data(Self.old).write(to: URL(fileURLWithPath: image))
    try await run(LFSPointerFilter.gitConfiguration(executable: cli) + ["add", "-A"])
    try await run(["commit", "-q", "-m", "base"])
    // A filter that fails, so the real git-lfs, which writes, never stands in.
    try await run(["config", "filter.lfs.process", "exit 1"])
    try Data(Self.new).write(to: URL(fileURLWithPath: image))
    let before = lfsAndRefs()

    let repository = try await git.locateRepository(at: repositoryPath)
    let document = try await git.loadDocument(.workingTree, in: repository)
    let file = try #require(document.files.first { $0.path == "button.png" })
    #expect(file.content == .lfs(old: Self.pointer(Self.old), new: Self.pointer(Self.new)))
    let request = SnapshotRequest(document: document, repository: repository, texts: [:], objectDirectory: objects, format: .sha1)
    let result = try await RoundSnapshot.capture(request, git: git)

    // The round's tree holds the pointer, as git would, and the content is copied by oid.
    #expect(result.contentNotKept.isEmpty)
    let blob = try #require(file.new?.blob)
    #expect(GitHash.blobID(Self.pointer(Self.new).bytes, like: blob) == blob)
    #expect(ObjectStore(root: objects).contains(blob, in: objects))
    let copy = LFSStore.path(of: Self.pointer(Self.new), in: LFSStore.reviewDirectory(forObjectDirectory: objects.path))
    #expect(FileManager.default.contents(atPath: copy) == Data(Self.new))
    #expect(lfsAndRefs() == before)

    // The working file changes and the store has nothing: the round's image is still read, from its copy.
    try Data(Self.old).write(to: URL(fileURLWithPath: image))
    var reading = repository
    reading.objectDirectories = [objects.path]
    let kept = try await git.lfsContent(Self.pointer(Self.new), path: "button.png", isWorkingTreeSide: false, in: reading)
    #expect(kept == Data(Self.new))

    // The snapshot of the code now, for the changes since a round, copies nothing.
    let scratch = root.appendingPathComponent("scratch/objects", isDirectory: true)
    var now = SnapshotRequest(
      document: try await git.loadDocument(.workingTree, in: repository), repository: repository, texts: [:],
      objectDirectory: scratch, format: .sha1)
    now.keepsLFSContent = false
    _ = try await RoundSnapshot.capture(now, git: git)
    #expect(!FileManager.default.fileExists(atPath: LFSStore.reviewDirectory(forObjectDirectory: scratch.path)))
    #expect(lfsAndRefs() == before)
  }
}

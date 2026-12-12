import Darwin
import Foundation
import Git
import Testing

@testable import ReviewStore

/// A round's snapshot: the base with each new side as the diff showed it, written only into the review's
/// object folder (see docs/agentic-features.md, "Snapshots").
@Suite struct GitTreeTests {
  @Test func entriesRoundTripInGitsOrder() throws {
    let blob = ObjectID(String(repeating: "a", count: 40))
    let tree = ObjectID(String(repeating: "b", count: 40))
    let entries = [
      TreeEntry(name: Array("a".utf8), mode: .directory, id: tree),
      TreeEntry(name: Array("a.txt".utf8), mode: .regular, id: blob),
      TreeEntry(name: Array("a-b".utf8), mode: .executable, id: blob),
      TreeEntry(name: Array("Z".utf8), mode: .symlink, id: blob),
    ]
    let bytes = GitTree.serialize(entries)
    let parsed = try GitTree.parse(bytes, format: .sha1)
    // A folder sorts as if its name ended in "/", so "a-b" and "a.txt" come before "a".
    #expect(parsed.map { String(decoding: $0.name, as: UTF8.self) } == ["Z", "a-b", "a.txt", "a"])
    #expect(Set(parsed) == Set(entries))
    #expect(String(decoding: bytes.prefix(6), as: UTF8.self) == "120000")
  }

  @Test func malformedTreesAreRefused() {
    #expect(throws: GitTree.Failure.malformed) { try GitTree.parse(Array("100644 a".utf8), format: .sha1) }
    #expect(throws: GitTree.Failure.malformed) { try GitTree.parse(Array("100644 a\0abc".utf8), format: .sha1) }
    #expect(throws: GitTree.Failure.malformed) { try GitTree.parse(Array("x a\0".utf8) + [UInt8](repeating: 1, count: 20), format: .sha1) }
  }
}

@Suite struct SnapshotTests {
  let root: URL
  let repositoryPath: String
  let git: Git
  let objects: URL

  init() throws {
    let base = temporaryFolder("SnapshotTests")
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
      lfsPointerFilter: nil)
  }

  func run(_ arguments: String..., environment: [String: String] = [:]) async throws -> String {
    var git = git
    git.additionalEnvironment.merge(environment) { $1 }
    return String(decoding: try await git.output(arguments, in: repositoryPath), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func write(_ path: String, _ text: String) throws {
    let url = URL(fileURLWithPath: repositoryPath).appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func remove(_ path: String) throws {
    try FileManager.default.removeItem(atPath: (repositoryPath as NSString).appendingPathComponent(path))
  }

  /// A repository with nested folders, committed, then edited in every way the diff shows.
  func editedRepository() async throws {
    _ = try await run("init", "-q", "-b", "main")
    try write("README.md", "Hello\n")
    try write("Sources/App/main.swift", "print(1)\n")
    try write("Sources/App/Old.swift", "let old = 1\nlet same = 2\nlet more = 3\nlet lines = 4\n")
    try write("Sources/Lib/a.swift", "let a = 1\n")
    try write("Sources/Lib/b.swift", "let b = 1\n")
    try write("Gone/only.txt", "bye\n")
    try write("tool.sh", "echo hi\n")
    try Data([0, 1, 2, 3, 255]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "base")

    try write("Sources/App/main.swift", "print(2)\nprint(3)\n")
    try remove("Sources/App/Old.swift")
    try write("Sources/App/New.swift", "let old = 1\nlet same = 2\nlet more = 3\nlet lines = 4\n")
    try remove("Sources/Lib/b.swift")
    try remove("Gone/only.txt")
    try write("Brand/New/Deep/file.txt", "deep\n")
    try write("notes.txt", "untracked\n")
    chmod(repositoryPath + "/tool.sh", 0o755)
    try Data([0, 1, 2, 9, 255]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    symlink("README.md", repositoryPath + "/link")
  }

  /// The document on screen and the new sides it shows, as the window gathers them at Send.
  func request() async throws -> SnapshotRequest {
    let repository = try await git.locateRepository(at: repositoryPath)
    let cache = ContentCache()
    let document = try await git.loadDocument(.workingTree, in: repository, cache: cache)
    var texts: [String: FileContent] = [:]
    for file in document.files {
      guard case .text = file.content, let new = file.new, new.blob != file.old?.blob else { continue }
      texts[new.path] = try await git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: repository, cache: cache)
    }
    return SnapshotRequest(
      document: document, repository: repository, texts: texts, objectDirectory: objects, format: .sha1)
  }

  /// Git's own tree for the working tree, built in a scratch index and object folder, never the repository's.
  func gitsTree() async throws -> String {
    let index = root.appendingPathComponent("scratch-index").path
    let scratch = root.appendingPathComponent("scratch-objects").path
    try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
    let environment = [
      "GIT_INDEX_FILE": index, "GIT_OBJECT_DIRECTORY": scratch,
      "GIT_ALTERNATE_OBJECT_DIRECTORIES": repositoryPath + "/.git/objects",
    ]
    _ = try await run("read-tree", "HEAD", environment: environment)
    _ = try await run("-c", "core.hooksPath=/dev/null", "add", "-A", environment: environment)
    return try await run("write-tree", "--missing-ok", environment: environment)
  }

  /// Every file under the repository's `.git/objects`, with its modification time.
  func repositoryObjects() throws -> [String: Date] {
    let folder = repositoryPath + "/.git/objects"
    var result: [String: Date] = [:]
    for path in FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? [] {
      let attributes = try FileManager.default.attributesOfItem(atPath: folder + "/" + path)
      result[path] = attributes[.modificationDate] as? Date
    }
    return result
  }

  @Test(arguments: ["a", "z"])
  func renameKeepsUntrackedReplacement(source: String) async throws {
    let destination = source == "a" ? "z" : "a"
    _ = try await run("init", "-q", "-b", "main")
    try write(source, "original\n")
    _ = try await run("add", source)
    _ = try await run("commit", "-q", "-m", "base")
    _ = try await run("mv", source, destination)
    try write(source, "replacement\n")

    let first = try await request()
    let files = first.document.files
    #expect(files.map(\.path) == ["a", "z"])
    #expect(files.first { $0.path == source }?.status == .untracked)
    #expect(files.first { $0.path == destination }?.status == .renamed(from: source, similarity: 100))
    let snapshot = try await RoundSnapshot.capture(first, git: git)
    #expect(snapshot.contentNotKept.isEmpty)
    #expect(snapshot.tree.rawValue == (try await gitsTree()))

    try write(source, "edited replacement\n")
    let edited = try await RoundSnapshot.capture(try await request(), git: git)
    #expect(edited.tree != snapshot.tree)
    #expect(edited.tree.rawValue == (try await gitsTree()))
  }

  @Test func theSnapshotIsTheTreeGitWouldWrite() async throws {
    try await editedRepository()
    try write("empty.txt", "")
    let emptyHash = try await run("hash-object", "--no-filters", "empty.txt")
    let before = try repositoryObjects()
    let result = try await RoundSnapshot.capture(try await request(), git: git)
    // Nothing in the repository was written or touched.
    #expect(try repositoryObjects() == before)

    #expect(result.contentNotKept.isEmpty)
    #expect(result.tree.rawValue == (try await gitsTree()))

    // The review's folder plus the repository hold the whole tree, and read back as the working tree.
    let reader = try ObjectReader(
      git: git, repository: try await git.locateRepository(at: repositoryPath), objectDirectory: objects)
    defer { Task { await reader.close() } }
    let listing = try await run(
      "ls-tree", "-r", result.tree.rawValue,
      environment: ["GIT_OBJECT_DIRECTORY": objects.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": repositoryPath + "/.git/objects"])
    #expect(listing.contains("100755 blob"))
    #expect(listing.contains("Brand/New/Deep/file.txt"))
    #expect(listing.contains("100644 blob \(emptyHash)\tempty.txt"))
    #expect(!listing.contains("Gone/"))
    #expect(!listing.contains("Old.swift"))
    let newMain = try #require(listing.split(separator: "\n").first { $0.hasSuffix("Sources/App/main.swift") })
    let mainID = ObjectID(String(newMain.split(separator: " ")[2].prefix(40)))
    #expect(try await reader.contents(of: [mainID])[mainID] == Array("print(2)\nprint(3)\n".utf8))

    // Changed content lives in the review's folder, not borrowed from the repository.
    #expect(ObjectStore(root: objects).contains(mainID, in: objects))
  }

  /// For a commit, the diff on screen is the commit, so its snapshot is the commit's own tree. Binary files
  /// come from the repository rather than the disk.
  @Test func aCommitsSnapshotIsItsTree() async throws {
    try await editedRepository()
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "edits")
    try Data([9, 9, 9, 0]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    let repository = try await git.locateRepository(at: repositoryPath)
    let cache = ContentCache()
    let document = try await git.loadDocument(.revision("HEAD"), in: repository, cache: cache)
    var texts: [String: FileContent] = [:]
    for file in document.files {
      guard case .text = file.content, let new = file.new, new.blob != file.old?.blob else { continue }
      texts[new.path] = try await git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: repository, cache: cache)
    }
    let result = try await RoundSnapshot.capture(
      SnapshotRequest(document: document, repository: repository, texts: texts, objectDirectory: objects, format: .sha1),
      git: git)
    #expect(result.contentNotKept.isEmpty)
    #expect(result.tree.rawValue == (try await run("rev-parse", "HEAD^{tree}")))
  }

  /// A file that becomes a folder, and a folder that becomes a file, give git's own tree. The new folder's
  /// file is added to the index as intent-to-add, because git does not list an untracked folder that
  /// replaces a tracked file (issue #24).
  @Test func filesAndFoldersCanSwap() async throws {
    _ = try await run("init", "-q", "-b", "main")
    try write("swap1", "a file\n")
    try write("swap2/a.txt", "in a folder\n")
    try write("a.b", "dot\n")
    try write("a0", "zero\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "base")

    try remove("swap1")
    try write("swap1/inner.txt", "now a folder\n")
    try remove("swap2")
    try write("swap2", "now a file\n")
    // A new folder named "a" sorts between "a.b" and "a0" in git's order.
    try write("a/new.txt", "sorted\n")
    _ = try await run("add", "-N", "swap1/inner.txt")

    let before = try repositoryObjects()
    let result = try await RoundSnapshot.capture(try await request(), git: git)
    #expect(try repositoryObjects() == before)
    #expect(result.contentNotKept.isEmpty)
    #expect(result.tree.rawValue == (try await gitsTree()))
  }

  /// "Changes since my review": the round's snapshot against a snapshot of the diff now, read through the
  /// review's folder.
  @Test func changesSinceShowOnlyWhatChangedAfterTheRound() async throws {
    try await editedRepository()
    let sent = try await RoundSnapshot.capture(try await request(), git: git)
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue)

    // The agent's later work: an edit to a file it had changed, an edit to one it had not, a file it added
    // and then removed, and a new file.
    try write("Sources/App/main.swift", "print(2)\nprint(3)\nprint(4)\n")
    try write("README.md", "Hello, again\n")
    try remove("Brand/New/Deep/file.txt")
    try write("later.txt", "new\n")
    let before = try repositoryObjects()
    let reviewObjects = try reviewFolderObjects()
    var since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: try await request()), git: git, cache: ContentCache())
    #expect(try repositoryObjects() == before)
    // The snapshot of the code now goes in a scratch folder, so comparing again never grows the review's.
    #expect(try reviewFolderObjects() == reviewObjects)
    let scratch = try #require(since.scratch?.directory)
    #expect(FileManager.default.fileExists(atPath: scratch.path))

    let files = Dictionary(uniqueKeysWithValues: since.document.files.map { ($0.path, $0.status) })
    #expect(files == [
      "Sources/App/main.swift": .modified, "README.md": .modified, "Brand/New/Deep/file.txt": .deleted,
      "later.txt": .added,
    ])
    #expect(since.notCompared.isEmpty)

    // Both sides' content loads through the review's folder: the round's version and the version now.
    let main = try #require(since.document.files.first { $0.path == "Sources/App/main.swift" })
    let cache = ContentCache()
    let old = try await git.content(
      ContentRequest(comparison: since.document.comparison, file: main, side: .old), in: since.repository, cache: cache)
    let new = try await git.content(
      ContentRequest(comparison: since.document.comparison, file: main, side: .new), in: since.repository, cache: cache)
    #expect(old.text == "print(2)\nprint(3)\n")
    #expect(new.text == "print(2)\nprint(3)\nprint(4)\n")
    #expect(main.hunks.count == 1)
    #expect(try repositoryObjects() == before)
    #expect(try reviewFolderObjects() == reviewObjects)

    // Releasing the comparison deletes its scratch folder.
    since.scratch = nil
    #expect(!FileManager.default.fileExists(atPath: scratch.deletingLastPathComponent().path))
  }

  /// A collapsed untracked folder is in neither snapshot, so it is listed as not compared, not diffed.
  @Test func aCollapsedFolderIsListedAsNotCompared() async throws {
    try await editedRepository()
    let sent = try await RoundSnapshot.capture(try await request(), git: git)
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue,
      contentNotKept: ["build/"])
    let since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: try await request()), git: git, cache: ContentCache())
    #expect(since.notCompared == ["build/"])
    #expect(since.document.files.isEmpty)
  }

  /// Every file in the review's object folder.
  func reviewFolderObjects() throws -> Set<String> {
    Set(FileManager.default.enumerator(atPath: objects.path)?.allObjects as? [String] ?? [])
  }

  /// A binary the round could not keep is listed, not compared, so git never reads the missing object.
  @Test func changesSinceSkipContentTheRoundDidNotKeep() async throws {
    try await editedRepository()
    let shown = try await request()
    try Data([7, 7, 7, 0]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    let sent = try await RoundSnapshot.capture(shown, git: git)
    #expect(sent.contentNotKept == ["image.bin"])
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue,
      contentNotKept: sent.contentNotKept)

    let since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: try await request()), git: git, cache: ContentCache())
    #expect(since.notCompared == ["image.bin"])
    #expect(since.document.files.isEmpty)
  }

  @Test func aRoundWithoutASnapshotCannotBeCompared() async throws {
    try await editedRepository()
    let round = Round(id: RoundID(1), reviewID: ReviewID(1), number: 2, sentAt: Date())
    await #expect(throws: ChangesSinceError.noSnapshot(round: 2)) {
      try await ChangesSince.load(
        ChangesSinceRequest(round: round, current: try await request()), git: git, cache: ContentCache())
    }
  }

  @Test func aSecondSnapshotWritesOnlyWhatChanged() async throws {
    try await editedRepository()
    let first = try await RoundSnapshot.capture(try await request(), git: git)
    #expect(first.objectsWritten > 0)
    let again = try await RoundSnapshot.capture(try await request(), git: git)
    #expect(again.tree == first.tree)
    #expect(again.objectsWritten == 0)
  }

  /// A binary file is read at Send, and kept only if it still has the id the diff showed.
  @Test func aBinaryFileThatChangedSinceDisplayIsNotKept() async throws {
    try await editedRepository()
    let shown = try await request()
    try Data([7, 7, 7, 0]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    let result = try await RoundSnapshot.capture(shown, git: git)
    #expect(result.contentNotKept == ["image.bin"])
    // The entry keeps the id that was shown.
    let shownID = try #require(shown.document.files.first { $0.path == "image.bin" }?.new?.blob)
    let listing = try await run(
      "ls-tree", result.tree.rawValue, "image.bin",
      environment: ["GIT_OBJECT_DIRECTORY": objects.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": repositoryPath + "/.git/objects"])
    #expect(listing.contains(shownID.rawValue))
  }

  /// Text comes from the diff, not the disk, so an edit after the last refresh is not in the round.
  @Test func textIsWhatTheDiffShowedNotTheDisk() async throws {
    try await editedRepository()
    let shown = try await request()
    try write("Sources/App/main.swift", "print(\"later\")\n")
    let result = try await RoundSnapshot.capture(shown, git: git)
    let shownID = try #require(shown.document.files.first { $0.path == "Sources/App/main.swift" }?.new?.blob)
    #expect(ObjectStore(root: objects).contains(shownID, in: objects))
    #expect(result.contentNotKept.isEmpty)
  }

  @Test func aTextFileThatDidNotLoadIsListed() async throws {
    try await editedRepository()
    var shown = try await request()
    shown.texts["Sources/App/main.swift"] = nil
    let result = try await RoundSnapshot.capture(shown, git: git)
    #expect(result.contentNotKept == ["Sources/App/main.swift"])
  }

  @Test func theWriterAppliesChangesToTheBase() async throws {
    let store = ObjectStore(root: objects)
    let blob = try store.writeBlob(Array("x\n".utf8), format: .sha1, into: objects)
    let writer = SnapshotWriter(objects: store, directory: objects, format: .sha1) { _ in [:] }
    // From the empty tree: a nested file, then removing it leaves the empty tree.
    let added = try await writer.write(
      base: nil, changes: [.file(path: "a/b/c.txt", mode: .regular, id: blob, content: .existing)])
    let removed = SnapshotWriter(objects: store, directory: objects, format: .sha1) { ids in
      var trees: [ObjectID: [UInt8]?] = [:]
      for id in ids { trees[id] = Self.readTree(id, from: objects) }
      return trees
    }
    let empty = try await removed.write(base: added.tree, changes: [.remove(path: "a/b/c.txt")])
    #expect(empty.tree.rawValue == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
    // A path git cannot store is refused, and an excluded folder is listed.
    await #expect(throws: SnapshotWriter.Failure.invalidPath("a/../b")) {
      try await writer.write(base: nil, changes: [.file(path: "a/../b", mode: .regular, id: blob, content: .existing)])
    }
    let excluded = try await writer.write(base: nil, changes: [.excluded(path: "build/")])
    #expect(excluded.contentNotKept == ["build/"])
  }

  /// Reads a tree the writer stored, through git, for the writer test.
  static func readTree(_ id: ObjectID, from objects: URL) -> [UInt8]? {
    let path = objects.path + "/" + id.rawValue.prefix(2) + "/" + id.rawValue.dropFirst(2)
    guard let compressed = FileManager.default.contents(atPath: path),
      let object = try? ObjectStore.inflate(Array(compressed), limit: 1 << 20, id: id),
      let nul = object.firstIndex(of: 0)
    else { return nil }
    return Array(object[(nul + 1)...])
  }
}

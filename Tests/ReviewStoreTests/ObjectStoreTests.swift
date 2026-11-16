import Foundation
import Git
import Testing

@testable import ReviewStore

@Suite struct ObjectStoreTests {
  let root: URL
  let objects: ObjectStore
  let folder: URL

  init() {
    root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("ObjectStoreTests-\(UUID().uuidString)", isDirectory: true)
    objects = ObjectStore(root: root)
    folder = objects.directory(repositoryKey: "project-0123", review: ReviewID(7))
  }

  @Test func layoutIsOneFolderPerReview() {
    #expect(folder.path == root.path + "/project-0123/7/objects")
  }

  @Test func blobRoundTrips() throws {
    let bytes = Array("line one\nline two\n".utf8)
    let id = try objects.writeBlob(bytes, format: .sha1, into: folder)

    #expect(id == GitHash.blobID(bytes))
    #expect(try objects.readBlob(id, from: folder) == bytes)
  }

  @Test func writingTwiceKeepsOneCopy() throws {
    let bytes = Array("same\n".utf8)
    let first = try objects.writeBlob(bytes, format: .sha1, into: folder)
    let second = try objects.writeBlob(bytes, format: .sha1, into: folder)

    #expect(first == second)
    let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { !$0.hasSuffix("/") }
    #expect(files.filter { $0.contains("/") }.count == 1)
    #expect(!files.contains { $0.contains("tmp_obj_") })
  }

  @Test func emptyAndLargeBlobsRoundTrip() throws {
    let empty: [UInt8] = []
    let large = (0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }

    for bytes in [empty, large] {
      let id = try objects.writeBlob(bytes, format: .sha1, into: folder)
      #expect(try objects.readBlob(id, from: folder) == bytes)
    }
  }

  /// Git itself reads what the store writes, for both hash formats, with the store as its only object folder.
  @Test(arguments: [ObjectFormat.sha1, .sha256])
  func gitReadsTheObjects(format: ObjectFormat) async throws {
    let repository = root.appendingPathComponent("repo-\(format.rawValue)")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    _ = try await git(["init", "-q", "--object-format=\(format.rawValue)", repository.path])
    let bytes = Array("hello\nworld\n".utf8)
    let id = try objects.writeBlob(bytes, format: format, into: folder)

    let environment = ["GIT_OBJECT_DIRECTORY": folder.path]
    #expect(try await git(["-C", repository.path, "cat-file", "-t", id.rawValue], environment: environment) == "blob\n")
    let printed = try await git(["-C", repository.path, "cat-file", "-p", id.rawValue], environment: environment)
    #expect(printed == "hello\nworld\n")
    #expect(id.rawValue.count == (format == .sha256 ? 64 : 40))
  }

  @Test func objectsAreReadOnlyAndFoldersOwnerOnly() throws {
    let id = try objects.writeBlob(Array("x\n".utf8), format: .sha1, into: folder)
    let path = objects.objectPath(id, in: folder)
    let fileMode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int

    #expect(fileMode == 0o444)
    #expect(folderMode == 0o700)
  }

  @Test func missingAndDamagedObjectsAreReported() throws {
    let missing = ObjectID("2222222222222222222222222222222222222222")
    #expect(throws: ObjectStoreError.missing(missing)) { try objects.readBlob(missing, from: folder) }

    let bytes = Array("original\n".utf8)
    let id = try objects.writeBlob(bytes, format: .sha1, into: folder)
    let path = objects.objectPath(id, in: folder)
    // Replace the object with a valid blob of other bytes, which hashes to a different id.
    let other = try ObjectStore.deflate(header: ObjectStore.header(count: 6), body: Array("other\n".utf8))
    chmod(path, 0o644)
    try Data(other).write(to: URL(fileURLWithPath: path))
    #expect(throws: ObjectStoreError.corrupt(id)) { try objects.readBlob(id, from: folder) }

    // A truncated stream is damaged too.
    let full = try ObjectStore.deflate(header: ObjectStore.header(count: bytes.count), body: bytes)
    try Data(full.prefix(full.count / 2)).write(to: URL(fileURLWithPath: path))
    #expect(throws: ObjectStoreError.corrupt(id)) { try objects.readBlob(id, from: folder) }
  }

  /// A comment keeps the bytes git stores, which hash to the id the diff showed.
  @Test func storedBytesRestoreTheOriginalEncoding() {
    let withMark: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("caf\u{e9}\n".utf8)
    let latin1: [UInt8] = [0x63, 0x61, 0x66, 0xE9, 0x0A, 0xFF, 0x0A]
    for stored in [withMark, latin1, Array("plain\n".utf8)] {
      let content = FileContent(id: GitHash.blobID(stored), decoding: stored)
      #expect(content.storedBytes == stored)
      #expect(GitHash.blobID(content.storedBytes) == content.id)
    }
  }

  @Test func removingAReviewDeletesItsFolder() throws {
    let review = Review(
      id: ReviewID(7), repositoryKey: "project-0123", commonDirectory: "/r/.git", worktree: "/r",
      comparison: "worktree", base: sampleBase.rawValue, objectFormat: .sha1, createdAt: Date())
    try objects.writeBlob(Array("x\n".utf8), format: .sha1, into: folder)

    try objects.removeObjects(of: review)
    #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path))
    // Removing again is fine.
    try objects.removeObjects(of: review)
  }
}

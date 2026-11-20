import Foundation
import Testing

@testable import Git

/// One side of an image file's bytes, for the image diff (see docs/base-features.md, "Image diff").
@Suite struct ImageBytesTests {
  /// Bytes that git calls binary, as an image's are.
  static func pngLike(_ marker: UInt8) -> [UInt8] {
    [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, marker] + Array(repeating: marker, count: 64)
  }

  @Test func bothSidesLoadAndAChangedFileSaysSo() async throws {
    let repository = try await TestRepository()
    try repository.write("Snapshots/button.png", bytes: Self.pngLike(1))
    try await repository.commitAll("base")
    try repository.write("Snapshots/button.png", bytes: Self.pngLike(2))
    let located = try await repository.locate()
    let document = try await repository.git.loadDocument(.workingTree, in: located)
    let file = try #require(document.files.first)
    #expect(file.imageFormat == .png)
    #expect(file.new?.blob != nil)

    let old = try await repository.git.imageBytes(
      ContentRequest(comparison: document.comparison, file: file, side: .old), in: located)
    let new = try await repository.git.imageBytes(
      ContentRequest(comparison: document.comparison, file: file, side: .new), in: located)
    #expect(Array(old) == Self.pngLike(1))
    #expect(Array(new) == Self.pngLike(2))

    // The agent rewrites the image after the diff was built: the next refresh shows it.
    try repository.write("Snapshots/button.png", bytes: Self.pngLike(3))
    await #expect(throws: GitError.contentChanged(path: "Snapshots/button.png")) {
      try await repository.git.imageBytes(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: located)
    }
  }

  @Test func aCommittedImageLoadsFromItsBlob() async throws {
    let repository = try await TestRepository()
    try repository.write("a.gif", bytes: Self.pngLike(1))
    try await repository.commitAll("base")
    try repository.write("a.gif", bytes: Self.pngLike(4))
    try await repository.commitAll("edit")
    let located = try await repository.locate()
    let document = try await repository.git.loadDocument(.revision("HEAD"), in: located)
    let file = try #require(document.files.first)
    #expect(file.imageFormat == .gif)
    let new = try await repository.git.imageBytes(
      ContentRequest(comparison: document.comparison, file: file, side: .new), in: located)
    #expect(Array(new) == Self.pngLike(4))
  }
}

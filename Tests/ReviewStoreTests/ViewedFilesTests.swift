import Dependencies
import Foundation
import Git
import Testing

@testable import ReviewStore

@Suite struct ViewedFilesTests {
  let temporary: TemporaryStore

  init() throws {
    temporary = try TemporaryStore()
  }

  @Test(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)))
  func marksAreKeptPerComparisonAndCleared() async throws {
    let store = temporary.store
    let staged = ReviewKey(commonDirectory: ReviewKey.sample.commonDirectory, worktree: ReviewKey.sample.worktree, comparison: .staged)
    try await store.setViewed(path: "a.swift", version: "v1", for: .sample)
    try await store.setViewed(path: "b.swift", version: "v2", for: .sample)
    try await store.setViewed(path: "a.swift", version: "v9", for: staged)
    #expect(try await store.viewedFiles(for: .sample) == ["a.swift": "v1", "b.swift": "v2"])
    #expect(try await store.viewedFiles(for: staged) == ["a.swift": "v9"])

    // Marking again records the new version, and nil clears the mark.
    try await store.setViewed(path: "a.swift", version: "v3", for: .sample)
    try await store.setViewed(path: "b.swift", version: nil, for: .sample)
    #expect(try await store.viewedFiles(for: .sample) == ["a.swift": "v3"])
    // Another process sees them.
    #expect(try await temporary.client().viewedFiles(for: .sample) == ["a.swift": "v3"])
  }

  @Test func aFilesVersionChangesWithEitherSideAndWithItsNotice() {
    let blobA = ObjectID(String(repeating: "a", count: 40))
    let blobB = ObjectID(String(repeating: "b", count: 40))
    func file(old: ObjectID?, new: ObjectID?, mode: FileMode = .regular, content: DiffFile.Content = .text(hunks: [])) -> DiffFile {
      DiffFile(
        status: .modified, old: FileSide(path: "a", mode: .regular, blob: old), new: FileSide(path: "a", mode: mode, blob: new),
        content: content, rows: 0..<1)
    }
    let base = ViewedFile.version(of: file(old: blobA, new: blobB))
    #expect(base == ViewedFile.version(of: file(old: blobA, new: blobB)))
    #expect(base != ViewedFile.version(of: file(old: blobA, new: blobA)))
    #expect(base != ViewedFile.version(of: file(old: blobB, new: blobB)))
    #expect(base != ViewedFile.version(of: file(old: blobA, new: blobB, mode: .executable)))
    #expect(
      ViewedFile.version(of: file(old: nil, new: nil, content: .tooLarge(byteCount: 1)))
        != ViewedFile.version(of: file(old: nil, new: nil, content: .tooLarge(byteCount: 2))))
  }
}

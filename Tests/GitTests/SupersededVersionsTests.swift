import Foundation
import Testing

@testable import Git

@Suite struct ContentRetentionTests {
  func content(_ text: String) -> FileContent {
    let bytes = Array(text.utf8)
    return FileContent(id: GitHash.blobID(bytes), utf8: bytes)
  }

  @Test func releasesWorkingTreeVersionsNoWindowHolds() {
    let retention = ContentRetention()
    let cache = ContentCache(retention: retention)
    let committed = content("committed\n")
    let first = content("first\n")
    let second = content("second\n")
    cache.insert(committed)
    cache.insert(first, workingTree: true)
    cache.insert(second, workingTree: true)
    let window = retention.makeHolder()
    let other = retention.makeHolder()

    retention.hold([committed.id, first.id], by: window)
    retention.hold([first.id], by: other)
    // The window moves on, but another window still shows the first version.
    retention.hold([committed.id, second.id], by: window)
    #expect(cache[first.id] != nil)

    retention.release(other)
    #expect(cache[first.id] == nil)
    #expect(cache[second.id] != nil)

    // Closing the last window releases its working-tree versions, never committed ones.
    retention.release(window)
    #expect(cache[second.id] == nil)
    #expect(cache[committed.id] != nil)
  }

  @Test func versionsNeverHeldStayUnderTheBound() {
    let retention = ContentRetention()
    let cache = ContentCache(retention: retention)
    let loaded = content("loaded during a job\n")
    cache.insert(loaded, workingTree: true)
    let window = retention.makeHolder()
    retention.hold([], by: window)
    #expect(cache[loaded.id] != nil)
  }

  @Test func countsLineIndexesAgainstTheBound() {
    let cache = ContentCache()
    let text = content(String(repeating: "a\n", count: 10_000))
    cache.insert(text)
    // 20,000 bytes of text and 10,001 four-byte line starts.
    #expect(cache.byteCount >= 20_000 + 10_001 * 4)
    #expect(cache.byteCount == text.memoryBytes)
  }

  static func id(_ number: Int) -> ObjectID { ObjectID(String(format: "%040x", number)) }

  /// A codemod across 12,000 files leaves 12,000 held working-tree ids. Marking more must stay cheap: the
  /// cap counts only unheld ids, so held ones are never filtered again.
  @Test(.timeLimit(.minutes(1))) func markingStaysCheapWithManyHeldIDs() {
    let retention = ContentRetention()
    let held = Set((0..<12_000).map(Self.id))
    for id in held { retention.markWorkingTree(id) }
    let window = retention.makeHolder()
    retention.hold(held, by: window)
    #expect(retention.unheldCount == 0)

    let start = ContinuousClock.now
    for number in 12_000..<15_000 { retention.markWorkingTree(Self.id(number)) }
    let elapsed = start.duration(to: .now)

    #expect(retention.unheldCount == 3_000)
    #expect(held.allSatisfy { retention.isWorkingTree($0) })
    // Re-filtering the held set on every mark took 12.6 s here. Marking is now O(1), amortized.
    #expect(elapsed < .seconds(5), "3,000 marks took \(elapsed)")
  }

  /// Past the limit, unheld ids are forgotten and left to the byte bound. Held ones are kept.
  @Test func theCapForgetsOnlyUnheldIDs() {
    let retention = ContentRetention()
    let held = Set((0..<5).map(Self.id))
    for id in held { retention.markWorkingTree(id) }
    let window = retention.makeHolder()
    retention.hold(held, by: window)
    for number in 100..<(100 + ContentRetention.unheldLimit) { retention.markWorkingTree(Self.id(number)) }
    #expect(retention.unheldCount == ContentRetention.unheldLimit)

    retention.markWorkingTree(Self.id(999_999))

    #expect(retention.unheldCount == 0)
    #expect(!retention.isWorkingTree(Self.id(100)))
    #expect(held.allSatisfy { retention.isWorkingTree($0) })
    // A forgotten id that is held later is not released when dropped: it was left to the byte bound.
    let cache = ContentCache(retention: retention)
    let content = FileContent(id: Self.id(100), utf8: Array("x\n".utf8))
    cache.insert(content)
    retention.hold(held.union([Self.id(100)]), by: window)
    retention.hold(held, by: window)
    #expect(cache[Self.id(100)] != nil)
  }

  @Test func aReleasedCacheStopsObserving() {
    let retention = ContentRetention()
    var cache: ContentCache? = ContentCache(retention: retention)
    let version = content("v\n")
    cache?.insert(version, workingTree: true)
    let window = retention.makeHolder()
    retention.hold([version.id], by: window)
    cache = nil
    // Nothing is left to notify, and nothing crashes.
    retention.release(window)
    #expect(!retention.isWorkingTree(version.id))
  }
}

/// A long run of rewrites of one file keeps the cache flat, because each superseded version leaves once the
/// window moves past it.
@Suite(.timeLimit(.minutes(5))) struct SupersededVersionsTests {
  @Test func rewritesOfOneFileKeepTheCacheFlat() async throws {
    let repo = try await TestRepository()
    func text(_ version: Int) -> String {
      (0..<300).map { "let value\($0) = \($0 == 150 ? version : $0)" }.joined(separator: "\n") + "\n"
    }
    try repo.write("f.swift", text(0))
    try repo.write("other.swift", "let other = 1\n")
    try await repo.commitAll()
    try repo.write("f.swift", text(1))
    try repo.write("notes.txt", "untracked 1\n")
    let repository = try await repo.locate()
    let retention = ContentRetention()
    let cache = ContentCache(retention: retention)
    let git = repo.git
    let (changes, continuation) = AsyncStream.makeStream(of: RepositoryChange.self)
    let refresher = LiveDocumentRefresher(changes: changes, delay: .milliseconds(1), retention: retention) {
      try await git.update(from: $0, in: repository, cache: cache)
    }
    var document = try await git.loadDocument(.workingTree, in: repository, cache: cache)

    /// What a window does: load every text side it shows.
    func show(_ document: DiffDocument) async throws {
      for file in document.files where file.isText {
        for side in DiffSide.allCases where file.side(side)?.blob != nil {
          _ = try await git.content(
            ContentRequest(comparison: document.comparison, file: file, side: side), in: repository, cache: cache)
        }
      }
    }

    var sizes: [Int: (count: Int, bytes: Int)] = [:]
    for version in 2...200 {
      try repo.write("f.swift", text(version))
      try repo.write("notes.txt", "untracked \(version)\n")
      continuation.yield(RepositoryChange(time: .now, paths: ["f.swift", "notes.txt"]))
      document = try await refresher.next(after: document).document
      try await show(document)
      if version == 20 || version == 200 { sizes[version] = (cache.count, cache.byteCount) }
    }

    let early = try #require(sizes[20])
    let late = try #require(sizes[200])
    #expect(late.count == early.count)
    #expect(late.bytes <= early.bytes + early.bytes / 20, "\(early.bytes) bytes at 20 rewrites, \(late.bytes) at 200")
  }
}

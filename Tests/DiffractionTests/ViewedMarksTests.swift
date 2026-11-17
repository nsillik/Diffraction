import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// Viewed marks in a window: saved in the store with the file's version, and reset when the file changes.
@MainActor
@Suite struct ViewedMarksTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ViewedMarksTests-\(UUID().uuidString)")
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  @Test func aMarkIsSavedAndResetsWhenTheFileChanges() async throws {
    let repository = repository
    let store = store
    let loads = LockIsolated(0)
    let path = SampleDiff.document.files[2].path
    try await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in
          var document = SampleDiff.document(following: following)
          // The third load sees the file edited.
          if loads.withValue({ $0 += 1; return $0 }) > 2 {
            document.files[2].new?.blob = ObjectID(String(repeating: "e", count: 40))
          }
          return document
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let file = try #require(model.sidebar.files.first { $0.path == path })
      #expect(!model.sidebar.isViewed(file))

      await model.viewedToggled(path)?.value
      #expect(model.sidebar.isViewed(file))
      let key = ReviewKey(repository: repository, comparison: .workingTree)
      #expect(try await store.viewedFiles(for: key) == [path: file.version])

      // A quick mark and unmark of another file leaves the store as the window shows it.
      let other2 = SampleDiff.document.files[3].path
      model.viewedToggled(other2)
      await model.viewedToggled(other2)?.value
      #expect(try await store.viewedFiles(for: key) == [path: file.version])

      // A new window reads the mark back.
      let other = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await other.load()
      await other.viewedMarksLoad?.value
      #expect(other.sidebar.isViewed(file))

      // The file changes, so its mark no longer shows.
      await model.reloadButtonTapped()
      let changed = try #require(model.sidebar.files.first { $0.path == path })
      #expect(changed.version != file.version)
      #expect(!model.sidebar.isViewed(changed))
      #expect(model.sidebar.viewedCount == 0)
    }
  }
}

/// A line comment on a generated file keeps its lines: the window loads that file in full, so a repository's
/// `.gitattributes` cannot collapse a comment out of the diff.
@MainActor
@Suite struct GeneratedCommentTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)
  nonisolated static let lockBytes = Array("{\n  \"a\": 1\n}\n".utf8)
  nonisolated static let lock = FileContent(id: GitHash.blobID(lockBytes), utf8: lockBytes)

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("GeneratedCommentTests-\(UUID().uuidString)")
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  /// package-lock.json, collapsed unless the repository value asks for it in full.
  nonisolated static func document(_ repository: Repository, following: DiffDocument?) -> DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(
        comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree),
      generation: following.map { $0.generation + 1 } ?? 0, firstRowID: following?.nextRowID ?? RowID(0))
    let new = FileSide(path: "package-lock.json", mode: .regular, blob: lock.id, lineCount: 3)
    if repository.shownGeneratedPaths.contains("package-lock.json") {
      builder.appendTextFile(
        status: .added, old: nil, new: new,
        hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, lines: [.added, .added, .added])])
    } else {
      builder.appendFile(status: .added, old: nil, new: new, content: .generated(added: 3, removed: 0))
    }
    return builder.build()
  }

  @Test func aGeneratedFileWithALineCommentLoadsInFull() async throws {
    let key = ReviewKey(repository: repository, comparison: .workingTree)
    try await withDependencies { $0.date.now = Date(timeIntervalSince1970: 1_800_000_000) } operation: {
      let review = try await store.startReview(for: key, base: ObjectID(String(repeating: "a", count: 40)))
      _ = try await store.addComment(
        .lines(path: "package-lock.json", side: .new, lines: 2...2, content: Self.lock), body: "Why this pin?", to: review)
    }
    let repository = repository
    let store = store
    let loads = LockIsolated<[Bool]>([])
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { repository, _, following in
          loads.withValue { $0.append(repository.shownGeneratedPaths.contains("package-lock.json")) }
          return Self.document(repository, following: following)
        },
        content: { _, _ in Self.lock })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      let task = Task { await model.task() }
      let deadline = ContinuousClock.now + .seconds(60)
      while model.diff?.document.files.first?.hunks.isEmpty != false, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
      }
      #expect(model.lineCommentPaths == ["package-lock.json"])
      #expect(model.diff?.document.files.first?.hunks.count == 1)
      // Not added to the reader's own choices: the comment is what keeps it shown.
      #expect(model.shownGeneratedPaths.isEmpty)
      task.cancel()
      await task.value
    }
    #expect(loads.value.first == false)
    #expect(loads.value.last == true)
  }
}

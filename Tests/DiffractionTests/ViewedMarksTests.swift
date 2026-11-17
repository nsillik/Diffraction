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

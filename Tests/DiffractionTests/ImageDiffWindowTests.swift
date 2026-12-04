import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// The window shows an image file in the image diff, in place of the diff, and goes back (see
/// docs/base-features.md, "Image diff").
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ImageDiffWindowTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ImageDiffWindowTests-\(UUID().uuidString)")
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  /// A document with an image and a text file.
  nonisolated static func document(following: DiffDocument?, image: ObjectID = ObjectID(String(repeating: "2", count: 40)))
    -> DiffDocument
  {
    let comparison = ResolvedComparison(
      comparison: .workingTree, base: .commit(ObjectID(String(repeating: "a", count: 40))), head: .workingTree)
    var builder =
      if let following {
        DiffDocumentBuilder(comparison: comparison, generation: following.generation + 1, firstRowID: following.nextRowID)
      } else {
        DiffDocumentBuilder(comparison: comparison)
      }
    builder.appendFile(
      status: .modified, old: FileSide(path: "button.png", mode: .regular, blob: ObjectID(String(repeating: "1", count: 40))),
      new: FileSide(path: "button.png", mode: .regular, blob: image), content: .binary)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "notes.txt", mode: .regular, blob: ObjectID(String(repeating: "3", count: 40)), lineCount: 1),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, lines: [.added])])
    return builder.build()
  }

  @Test func theSidebarOpensAnImageAndTheBannerGoesBack() async throws {
    let repository = repository
    let store = store
    try await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in Self.document(following: following) },
        content: { _, _ in throw CancellationError() },
        imageBytes: { _, request in throw GitError.contentUnavailable(path: request.file.path) })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      #expect(model.imageDiff == nil)

      model.sidebarFileSelected("button.png")
      let image = try #require(model.imageDiff)
      #expect(image.path == "button.png")
      await image.settle()
      #expect(image.new == .failed("The content of button.png is not available locally."))

      // Another file goes back to the diff.
      model.sidebarFileSelected("notes.txt")
      #expect(model.imageDiff == nil)

      // The diff's Show Image opens it too, and Show All Changes goes back.
      model.diff?.imageShowRequested?("button.png")
      #expect(model.imageDiff?.path == "button.png")
      model.imageDiffClosed()
      #expect(model.imageDiff == nil)
      #expect(model.diff?.isImageNotice(1) == true)

      // The next image opens in the mode the reader last picked, so stepping through snapshots keeps it.
      model.sidebarFileSelected("button.png")
      #expect(model.imageDiff?.mode == .twoUp)
      model.imageDiff?.mode = .difference
      model.imageDiffClosed()
      model.sidebarFileSelected("button.png")
      #expect(model.imageDiff?.mode == .difference)

      // The window holds one image at a time: going back frees the image diff, with its decoded pair.
      weak let shown = model.imageDiff
      #expect(shown != nil)
      model.imageDiffClosed()
      #expect(shown == nil)
    }
  }

  /// An image opened from the changes since a round follows the next comparison, as the agent re-records it.
  @Test func anImageFromTheChangesSinceFollowsTheNextComparison() async throws {
    let repository = repository
    let store = store
    let image = LockIsolated(ObjectID(String(repeating: "2", count: 40)))
    let key = ReviewKey(repository: repository, comparison: .workingTree)
    try await withDependencies { $0.date.now = Date(timeIntervalSince1970: 1_800_000_000) } operation: {
      let review = try await store.startReview(for: key, base: ObjectID(String(repeating: "a", count: 40)))
      _ = try await store.send(
        review.id, headCommit: nil,
        record: ReviewStore.RoundRecord(snapshot: SnapshotResult(tree: ObjectID(String(repeating: "c", count: 40)))))
      try await store.setShowsChangesSince(true, for: review.id)
    }
    try await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in Self.document(following: following, image: image.value) },
        content: { _, _ in throw CancellationError() },
        imageBytes: { _, request in throw GitError.contentUnavailable(path: request.file.path) })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
      $0.changesSince = ChangesSinceClient { request in
        ChangesSince(
          document: request.current.document, repository: request.current.repository, notCompared: [],
          currentTree: ObjectID(String(repeating: "d", count: 40)))
      }
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let reviewModel = try #require(model.review)
      let observer = Task { await reviewModel.observe() }
      defer { observer.cancel() }
      await waitUntil { model.changesSince?.diff != nil }

      model.showImage("button.png")
      #expect(model.imageDiff?.file.new?.blob == image.value)

      // The agent re-records the image; the review reloads, and the changes since compare again.
      let rerecorded = ObjectID(String(repeating: "5", count: 40))
      image.setValue(rerecorded)
      await model.reloadButtonTapped()
      await waitUntil { model.imageDiff?.file.new?.blob == rerecorded }
      #expect(model.imageDiff?.path == "button.png")

      // Counting from another point closes it, since it is the old point's (issue #74).
      let commit = CommitSummary(
        id: ObjectID(String(repeating: "6", count: 40)), subject: "Draw the button", author: "Agent", date: .now)
      model.changesSincePointChosen(.commit(commit))
      #expect(model.imageDiff == nil)
    }
  }
}

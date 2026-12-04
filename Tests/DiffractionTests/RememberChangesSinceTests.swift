import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// A window opens on "Changes Since My Review" when the review's last window showed it (issue #56).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RememberChangesSinceTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)
  nonisolated static let tree = ObjectID(String(repeating: "c", count: 40))
  /// Set to make comparisons fail.
  let comparisonFailure = LockIsolated<(any Error)?>(nil)
  let comparisons = LockIsolated(0)
  /// What each comparison was counted from.
  let points = LockIsolated<[ChangesSincePoint]>([])
  /// The branch's recent commits, newest first.
  let commits = LockIsolated<[CommitSummary]>([])
  /// Where each commit compared from stands, by the id asked for. Any other is on the branch.
  let standings = LockIsolated<[ObjectID: CommitStanding]>([:])
  /// Holds comparisons, when set.
  let gate = LockIsolated<ComparisonGate?>(nil)
  let clock = TestClock()

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("RememberChangesSinceTests-\(UUID().uuidString)")
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  var key: ReviewKey { ReviewKey(repository: repository, comparison: .workingTree) }

  /// A review with one round, recorded with a snapshot unless `snapshot` is false, that remembers `shows`.
  func review(rounds: Int = 1, snapshot: Bool = true, shows: Bool = true) async throws -> Review {
    try await withDependencies { $0.date.now = Date(timeIntervalSince1970: 1_800_000_000) } operation: {
      let review = try await store.startReview(for: key, base: SampleDiff.document.comparison.base.id)
      for _ in 0..<rounds {
        let record = ReviewStore.RoundRecord(
          snapshot: snapshot ? SnapshotResult(tree: Self.tree) : nil, snapshotProblem: snapshot ? nil : "No disk")
        _ = try await store.send(review.id, headCommit: nil, record: record)
      }
      try await store.setShowsChangesSince(shows, for: review.id)
      return review
    }
  }

  /// Opens a window on the review, as `diffraction .` does, and runs `check` while it observes the store.
  func withWindow(_ check: (ComparisonWindowModel) async throws -> Void) async throws {
    let repository = repository
    let store = store
    let failure = comparisonFailure
    let comparisons = comparisons
    let points = points
    let commits = commits
    let standings = standings
    let gate = gate
    try await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in repository }, changedFiles: { _, _ in [] },
        recentCommits: { _, _ in commits.value },
        commit: { _, revision in
          guard let commit = commits.value.first(where: { $0.id.rawValue.hasPrefix(revision) }) else {
            throw GitError.unknownRevision(revision)
          }
          return commit
        })
      $0.diff = DiffClient(
        document: { _, _, following in SampleDiff.document(following: following) },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = clock
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
      $0.changesSince = ChangesSinceClient { request in
        comparisons.withValue { $0 += 1 }
        points.withValue { $0.append(request.point) }
        await gate.value?.hold()
        if let error = failure.value { throw error }
        return ChangesSince(
          document: request.current.document, repository: request.current.repository, notCompared: [],
          currentTree: Self.tree,
          standing: request.point.commit.map { standings.value[$0.id] ?? .onBranch })
      }
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let review = try #require(model.review)
      let observer = Task { await review.observe() }
      defer { observer.cancel() }
      try await check(model)
    }
  }

  @Test func aWindowOpensOnTheChangesSinceWhenTheReviewLastShowedThem() async throws {
    _ = try await review()
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      #expect(model.changesSince?.point.round?.number == 1)
      #expect(model.changesSinceFallback == nil)

      // Turning them off is remembered too.
      model.changesSinceToggled()
      await waitUntil { model.review?.showsChangesSince == false }
      let stored = try await store.draftReview(for: key)
      #expect(stored?.showsChangesSince == false)
      model.changesSinceToggled()
      await waitUntil { model.review?.showsChangesSince == true }
    }
  }

  @Test func aWindowOpensOnTheWholeReviewWhenItLastShowedIt() async throws {
    _ = try await review(shows: false)
    try await withWindow { model in
      await waitUntil { model.review?.hasLoaded == true }
      #expect(model.changesSince == nil)
      #expect(model.changesSinceFallback == nil)
    }
  }

  /// A review with no rounds has nothing to compare with, so it opens on the whole review without a word.
  @Test func aReviewWithNoRoundsOpensOnTheWholeReview() async throws {
    _ = try await review(rounds: 0)
    try await withWindow { model in
      await waitUntil { model.review?.hasLoaded == true }
      #expect(model.changesSince == nil)
      #expect(model.changesSinceFallback == nil)
    }
  }

  @Test func aRoundWithoutASnapshotOpensOnTheWholeReviewAndSaysWhy() async throws {
    _ = try await review(snapshot: false)
    try await withWindow { model in
      await waitUntil { model.changesSinceFallback != nil }
      #expect(model.changesSince == nil)
      #expect(model.changesSinceFallback?.contains("round 1 did not record the diff") == true)
      #expect(comparisons.value == 0)
      // The choice stays, for when there is something to compare.
      #expect(model.review?.showsChangesSince == true)
      model.changesSinceFallbackDismissed()
      #expect(model.changesSinceFallback == nil)
    }
  }

  @Test func aComparisonThatFailsOpensOnTheWholeReviewAndSaysWhy() async throws {
    _ = try await review()
    comparisonFailure.setValue(ChangesSinceError.noSnapshot(round: 1))
    try await withWindow { model in
      await waitUntil { model.changesSinceFallback != nil }
      #expect(model.changesSince == nil)
      #expect(model.changesSinceFallback?.hasPrefix("Opened on the whole review, because the changes since round 1 cannot be shown.") == true)
      #expect(model.review?.showsChangesSince == true)
    }
  }

  /// A git failure is told by git's own complaint, not the command it ran.
  @Test func aGitFailureSaysWhatGitSaid() {
    let error = GitError.commandFailed(
      arguments: ["diff-tree", "-r", "-z", "abc", "def"], status: 128, message: "fatal: bad object abc\nmore")
    #expect(ChangesSinceModel.shortReason(error) == "git said: fatal: bad object abc")
  }

  /// A quick off and on stores the last choice, whatever order the writes would otherwise land in.
  @Test func aQuickOffAndOnStoresTheLastChoice() async throws {
    _ = try await review()
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      model.changesSinceToggled()
      model.changesSinceToggled()
      model.changesSinceToggled()
      await waitUntil { model.review?.showsChangesSince == false }
      #expect(model.changesSince == nil)
      let stored = try await store.draftReview(for: key)
      #expect(stored?.showsChangesSince == false)
    }
  }
}

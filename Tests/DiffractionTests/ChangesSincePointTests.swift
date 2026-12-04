import ConcurrencyExtras
import Dependencies
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// Holds comparisons until they are released, whether or not they are cancelled, as a slow git does.
final class ComparisonGate: Sendable {
  let started = AsyncStream.makeStream(of: Void.self)
  private let waiting = LockIsolated<[CheckedContinuation<Void, Never>]>([])

  func hold() async {
    await withCheckedContinuation { continuation in
      waiting.withValue { $0.append(continuation) }
      started.continuation.yield()
    }
  }

  /// Lets the comparison that has waited longest finish.
  func release() {
    waiting.withValue { $0.isEmpty ? nil : $0.removeFirst() }?.resume()
  }
}

/// Choosing the round or commit the changes since are counted from (issue #74).
extension RememberChangesSinceTests {
  nonisolated static func commit(_ digit: String, _ subject: String) -> CommitSummary {
    CommitSummary(
      id: ObjectID(String(repeating: digit, count: 40)), subject: subject, author: "Agent",
      date: Date(timeIntervalSince1970: 1_800_000_000))
  }

  @Test func anEarlierRoundIsComparedWithUntilANewRoundIsRecorded() async throws {
    let saved = try await review(rounds: 3)
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      let review = try #require(model.review)
      #expect(model.changesSinceName == "Last Round")

      model.changesSincePointChosen(.round(review.rounds[0]))
      // The old point's diff never shows under the new point's name.
      #expect(model.changesSince?.diff == nil)
      #expect(model.subtitle == "Changes since round 1")
      await waitUntil { model.changesSince?.diff != nil }
      #expect(points.value.last?.round?.number == 1)

      // The choice is the window's, so it outlives a look at the whole review.
      model.changesSinceToggled()
      #expect(model.changesSinceName == "Round 1")
      model.changesSinceToggled()
      await waitUntil { model.changesSince?.diff != nil }
      #expect(points.value.last?.round?.number == 1)

      // A round recorded anywhere, such as in another window on the review, starts the next comparison fresh.
      _ = try await store.markReviewed(
        saved.id, headCommit: nil, record: ReviewStore.RoundRecord(snapshot: SnapshotResult(tree: Self.tree)))
      await waitUntil { model.changesSince?.point.round?.number == 4 && model.changesSince?.isLoading == false }
      #expect(points.value.last?.round?.number == 4)
      #expect(model.changesSinceName == "Last Round")
    }
  }

  @Test func aCommitIsComparedWithAndNamedInTheBanner() async throws {
    _ = try await review()
    let newest = Self.commit("a", "Fix the list header")
    commits.setValue([newest, Self.commit("b", "Add the list")])
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil && model.changesSince?.commits.count == 2 }
      #expect(model.changesSince?.commits.map(\.subject) == ["Fix the list header", "Add the list"])

      model.changesSincePointChosen(.commit(newest))
      await waitUntil { model.changesSince?.diff != nil }
      #expect(points.value.last == .commit(newest))
      #expect(model.changesSince?.point.bannerTitle() == "Changes since aaaaaaaa, Fix the list header")
      #expect(model.changesSince?.notes == [])

      // A relaunch opens on the latest round: only that the mode is on is remembered.
      #expect(model.review?.showsChangesSince == true)
    }
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      #expect(model.changesSince?.point.round?.number == 1)
    }
  }

  /// The choice stays the commit the reader chose, so what a rewrite changed is never hidden.
  @Test func aRewrittenCommitStaysTheChoiceAndSaysWhereItWent() async throws {
    _ = try await review()
    let original = Self.commit("a", "Fix the list header")
    let dropped = Self.commit("d", "Dropped")
    standings.setValue([
      original.id: .rewritten(as: Self.commit("c", "Fix the list header")), dropped.id: .notOnBranch,
    ])
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      model.changesSincePointChosen(.commit(original))
      #expect(model.changesSince?.sidebar.files.isEmpty == true)
      await waitUntil { model.changesSince?.diff != nil }
      #expect(model.changesSince?.notes == ["aaaaaaaa was rewritten as cccccccc."])
      #expect(model.review?.changesSincePoint == .commit(original))

      model.changesSincePointChosen(.commit(dropped))
      await waitUntil { model.changesSince?.diff != nil }
      #expect(model.changesSince?.notes == ["dddddddd is not on the branch now."])
    }
  }

  /// Cancel in the sheet, while the revision is being checked, leaves the point as it was.
  @Test func aCancelledRevisionChangesNothing() async throws {
    _ = try await review()
    commits.setValue([Self.commit("a", "Fix the list header")])
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      let entering = Task { await model.changesSinceRevisionEntered("aaaa") }
      entering.cancel()
      _ = await entering.value
      #expect(model.changesSince?.point.round?.number == 1)
    }
  }

  @Test func aSearchTypedWhileComparingIsKept() async throws {
    _ = try await review(rounds: 2)
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      model.searchText = "before"
      let held = ComparisonGate()
      gate.setValue(held)
      var started = held.started.stream.makeAsyncIterator()
      model.changesSincePointChosen(.round(try #require(model.review?.rounds.first)))
      await started.next()
      model.searchText = "during"
      held.release()
      await waitUntil { model.changesSince?.diff != nil }
      #expect(model.changesSince?.diff?.searchQuery == "during")
    }
  }

  /// The round a window reopened on is not blamed for a failure of the point chosen since.
  @Test func aChosenPointThatFailsInARestoredWindowSaysSoInPlace() async throws {
    _ = try await review()
    let held = ComparisonGate()
    gate.setValue(held)
    comparisonFailure.setValue(GitError.unknownRevision("gone"))
    try await withWindow { model in
      var started = held.started.stream.makeAsyncIterator()
      await started.next()
      model.changesSincePointChosen(.commit(Self.commit("a", "Fix the list header")))
      await started.next()
      held.release()
      held.release()
      await waitUntil { model.changesSince?.problem != nil || model.changesSinceFallback != nil }
      #expect(model.changesSinceFallback == nil)
      #expect(model.changesSince?.problem == "gone does not name a commit in this repository.")
    }
  }

  /// A comparison given up on that finishes late does not start another beside the new point's.
  @Test func aLateComparisonDoesNotRunAgainBesideTheNewPoints() async throws {
    _ = try await review(rounds: 2)
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil && model.changesSince?.isLoading == false }
      let since = try #require(model.changesSince)
      let review = try #require(model.review)
      let held = ComparisonGate()
      gate.setValue(held)
      var started = held.started.stream.makeAsyncIterator()
      model.changesSincePointChosen(.round(review.rounds[0]))
      await started.next()
      await clock.advance(by: ChangesSinceModel.timeLimit)
      await waitUntil { since.timedOut }

      let commit = Self.commit("a", "Fix the list header")
      model.changesSincePointChosen(.commit(commit))
      await started.next()
      // A refresh asks for one more comparison after the one running.
      since.reload(review: review)
      let before = comparisons.value
      held.release()
      await Task.megaYield()
      #expect(comparisons.value == before)

      gate.setValue(nil)
      held.release()
      await waitUntil { since.diff != nil && !since.isLoading }
      #expect(comparisons.value == before + 1)
      #expect(since.point == .commit(commit))
    }
  }

  @Test func theToolbarNamesTheChosenPoint() async throws {
    _ = try await review(rounds: 2)
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      model.changesSincePointChosen(.round(try #require(model.review?.rounds.first)))
      #expect(model.changesSinceHelp == "Show the whole review again")
      model.changesSinceToggled()
      #expect(model.changesSinceName == "Round 1")
      #expect(model.changesSinceHelp == "Show only what changed since round 1")
    }
  }

  @Test func aTypedRevisionIsComparedWithOrSaysWhyNot() async throws {
    _ = try await review()
    commits.setValue([Self.commit("a", "Fix the list header")])
    try await withWindow { model in
      await waitUntil { model.changesSince?.diff != nil }
      #expect(await model.changesSinceRevisionEntered("nope") == "nope does not name a commit in this repository.")
      #expect(model.changesSince?.point.round?.number == 1)
      #expect(await model.changesSinceRevisionEntered(" aaaa ") == nil)
      await waitUntil { model.changesSince?.diff != nil }
      #expect(points.value.last == .commit(commits.value[0]))
    }
  }

  @Test func theMenuNamesEachRoundsKindAndTime() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let time = now.formatted(.dateTime.hour().minute())
    var round = Round(id: RoundID(1), reviewID: ReviewID(1), number: 2, sentAt: now, snapshotTree: "t")
    #expect(ChangesSincePoint.round(round).menuTitle(now: now) == "Round 2, Sent at \(time)")
    #expect(ChangesSincePoint.round(round).bannerTitle(now: now) == "Changes since round 2, sent at \(time)")
    round.approved = true
    #expect(ChangesSincePoint.round(round).menuTitle(now: now) == "Round 2, Approved at \(time)")
    round.approved = false
    round.checkpoint = true
    round.snapshotTree = nil
    #expect(ChangesSincePoint.round(round).menuTitle(now: now) == "Round 2, Reviewed at \(time), diff not recorded")
    // A round from another day says which.
    #expect(ChangesSincePoint.round(round).menuTitle(now: now.addingTimeInterval(3 * 86_400)).contains("Reviewed on "))
  }
}

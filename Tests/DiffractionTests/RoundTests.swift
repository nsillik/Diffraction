import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// What each send records with its round, and the rounds the inspector lists (see docs/agentic-features.md,
/// "Changes since my review").
extension WindowReviewModelTests {
  @Test func aRoundRecordsTheDiffOnScreen() async throws {
    sessions.live.setValue([FakeSessions.session("here", name: "fix auth", status: "busy")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.sendToAgent(headCommit: { "abc" }, unseenChanges: { UnseenChanges(paths: ["later.swift"]) })
    let saved = try #require(review.review)
    let round = try #require(try await store.rounds(of: saved.id).first)
    #expect(round.snapshotTree == Self.snapshotTree.rawValue)
    #expect(round.changedAfterViewing == ["later.swift"])
    #expect(round.agentBusy == true)
    #expect(round.snapshotProblem == nil)

    // The snapshot is made from the document on screen and its new sides, into the review's own folder.
    let request = try #require(snapshotRequests.value.first)
    #expect(request.document.files.map(\.path) == ["a.swift"])
    #expect(request.texts["a.swift"] == Self.newText)
    #expect(request.objectDirectory == store.objects.directory(for: saved))
    #expect(request.format == .sha1)

    await waitUntil { review.rounds.count == 1 }
    #expect(review.lastRoundAgentWasBusy)
    let summary = try #require(review.roundSummaries.first)
    #expect(summary.delivery == "Pushed to fix auth")
    #expect(summary.commentCount == 1)
    #expect(summary.notes == [
      WindowReviewModel.busyNote, "1 file changed after you last looked, before you sent.",
    ])
  }

  /// Send never waits or retries for the snapshot: without one, the round is sent and says why.
  @Test func aRoundIsSentWhenItsSnapshotFails() async throws {
    snapshotFailure.setValue(SnapshotWriter.Failure.missingTree(ObjectID(String(repeating: "d", count: 40))))
    let (review, diff) = make()
    let observer = Task { [diff] in
      await review.observe()
      _ = diff
    }
    defer { observer.cancel() }
    review.copyPrompt = { _ in }
    review.commentOnReview()
    let composer = try #require(review.composers.first)
    composer.text = "Hi"
    await composer.submitTapped()
    await waitUntil { review.canSend }

    await review.sendToAgent(headCommit: { nil })
    let saved = try #require(review.review)
    let round = try #require(try await store.rounds(of: saved.id).first)
    #expect(round.snapshotTree == nil)
    #expect(round.snapshotProblem == "The base tree dddddddd is not in the repository.")
    await waitUntil { review.rounds.count == 1 }
    #expect(review.roundSummaries.first?.notes == [
      "The diff you sent could not be recorded. The base tree dddddddd is not in the repository."
    ])
    #expect(review.roundSummaries.first?.delivery == "Prompt copied")
  }

  @Test func roundsAreListedNewestFirstWithTheirPickUp() async throws {
    sessions.live.setValue([FakeSessions.session("here", name: "fix auth")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(headCommit: { nil })
    let saved = try #require(review.review)
    try await store.markPickedUp(saved.id, by: SessionEnvironment(id: "here"))
    _ = try await store.setStatus(.open, of: [review.threads[0].id], by: .user)
    _ = try await store.send(
      saved.id, headCommit: nil,
      record: ReviewStore.RoundRecord(snapshot: SnapshotResult(tree: Self.snapshotTree, contentNotKept: ["image.png"])))

    await waitUntil { review.rounds.count == 2 }
    let summaries = review.roundSummaries
    #expect(summaries.map(\.number) == [2, 1])
    #expect(summaries[0].delivery == "Sent")
    #expect(summaries[0].notes == ["Content not kept: image.png."])
    #expect(summaries[1].pickedUp?.hasPrefix("Picked up by fix auth at ") == true)
    #expect(summaries[1].commentCount == 1)
    #expect(summaries[0].commentCount == 0)
  }

  /// After a rescan, the round cannot list every unseen file, and says so.
  @Test func aRescanSaysFilesMayHaveChanged() {
    var round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: "t",
      changedAfterViewingUnknown: true)
    #expect(WindowReviewModel.notes(for: round) == ["Files may have changed after you last looked, before you sent."])
    round.changedAfterViewing = ["a", "b"]
    #expect(WindowReviewModel.notes(for: round) == ["2 or more files changed after you last looked, before you sent."])
  }

  /// Rounds sent before milestone 3 have no snapshot, and say so.
  @Test func anOldRoundSaysItHasNoSnapshot() {
    let round = Round(id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date())
    #expect(WindowReviewModel.notes(for: round) == ["Sent before Diffraction recorded rounds' diffs."])
  }
}

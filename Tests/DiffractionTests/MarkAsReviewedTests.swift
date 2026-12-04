import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// Mark as Reviewed: a checkpoint round that sends nothing, which changes since start from (issue #63).
extension WindowReviewModelTests {
  @Test func markingReviewedStartsAReviewAndSendsNothing() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    _ = await diff.content(file: 0, side: .new)
    #expect(review.review == nil)
    #expect(review.canMarkReviewed)

    await review.sendToAgent(.checkpoint) { "abc" }
    await waitUntil { review.review != nil && review.rounds.count == 1 }
    let round = try #require(review.rounds.first)
    #expect(round.checkpoint)
    #expect(round.headCommit == "abc")
    #expect(round.snapshotTree == Self.snapshotTree.rawValue)
    #expect(review.lastSend == .markedReviewed(round: 1))
    #expect(copied.isEmpty)
    #expect(sessions.pushes.value.isEmpty)
    #expect(review.roundSummaries.first?.checkpoint == true)
    #expect(review.roundSummaries.first?.delivery == "Nothing sent")

    // Undoing it takes the review it started too, and the footer says so.
    await review.undoMarkReviewed()
    #expect(review.lastSend == .checkpointUndone(round: 1, removedReview: true))
    #expect(SidebarView.checkpointUndoneText(round: 1, removedReview: true) == "Round 1 was undone, and the review it had started was removed.")
    await waitUntil { review.review == nil }
  }

  @Test func draftsWaitForTheNextSendWhichSaysTheCodeWasReviewed() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }

    await review.sendToAgent(.checkpoint) { nil }
    await waitUntil { review.rounds.count == 1 }
    // The draft is still a draft, so it can still be sent.
    #expect(review.threads.first?.comment.isDraft == true)
    #expect(review.canSend)
    #expect(!review.isWaitingForAgent)

    await review.sendToAgent { nil }
    await waitUntil { review.rounds.count == 2 }
    let saved = try #require(review.review)
    #expect(copied == [AgentPrompt.text(review: saved.id, openComments: 1, checkpoint: 1)])
  }

  /// A checkpoint after a send leaves the agent's turn as it was: Send Again repeats the round that was sent.
  @Test func aCheckpointAfterASendLeavesTheAgentsTurnAlone() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    await review.sendToAgent { nil }
    await waitUntil { review.isWaitingForAgent }

    await review.sendToAgent(.checkpoint) { nil }
    await waitUntil { review.rounds.count == 2 }
    #expect(review.isWaitingForAgent)
    #expect(review.agentStatus == "sent in round 1, waiting for the agent")
    #expect(review.canSendAgain)

    await review.sendAgain()
    #expect(review.lastSend.map { if case let .copied(round, _, _, _, again) = $0 { round == 1 && again } else { false } } == true)
    #expect(copied.count == 2)
    #expect(review.rounds.count == 2)
  }

  @Test func changesSinceStartFromTheCheckpoint() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { nil }
    await waitUntil { review.rounds.count == 1 }
    await review.sendToAgent(.checkpoint) { nil }
    #expect(review.rounds.map(\.number) == [1, 2])

    let since = ChangesSinceModel(round: review.rounds[1], repositoryName: "project")
    withTestDependencies { since.reload(review: review) }
    await waitUntil { since.diff != nil && !since.isLoading }
    #expect(changesSinceRequests.value.last?.point.round?.number == 2)
    #expect(changesSinceRequests.value.last?.point.round?.checkpoint == true)
  }

  @Test func aCheckpointCanBeUndoneUntilSomethingHappens() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(.checkpoint) { nil }
    await waitUntil { review.rounds.count == 1 }
    #expect(review.undoableCheckpoint?.number == 1)

    await review.undoMarkReviewed()
    #expect(review.rounds.isEmpty)
    #expect(review.lastSend == .checkpointUndone(round: 1))
    #expect(review.undoableCheckpoint == nil)

    // A status change since the checkpoint ends it, as the store would refuse.
    await review.sendToAgent { nil }
    await waitUntil { review.rounds.count == 1 }
    await review.sendToAgent(.checkpoint) { nil }
    await waitUntil { review.rounds.count == 2 && review.undoableCheckpoint != nil }
    let thread = try #require(review.threads.first)
    _ = try await store.setStatus(.addressed, of: [thread.id], by: .agent(session: nil))
    await waitUntil { review.undoableCheckpoint == nil }
  }

  /// After the agent rebases onto newer upstream commits, the review's base moves, and rounds keep the base
  /// their snapshot was built on (issue #60).
  @Test func aRebaseMovesTheReviewsBaseAndRoundsKeepTheirs() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { nil }
    await waitUntil { review.rounds.count == 1 }
    let newBase = ObjectID(String(repeating: "d", count: 40))
    let oldBase = Self.base
    let moved = MovedBase(
      commit: newBase, move: UpstreamMove(upstream: "main", oldFork: oldBase, newFork: newBase), inReviewFolder: false)
    movedBase.setValue(moved)
    var baseChanges: [ObjectID?] = []
    review.baseChanged = { baseChanges.append($0) }

    var repository = repository
    repository.pinnedBase = Self.base
    await review.checkBaseMoved(in: repository)
    await waitUntil { review.review?.base == newBase.rawValue }
    #expect(baseChanges.last == newBase)
    #expect(review.lastBaseMove?.commit == newBase)
    #expect(review.rounds.first?.base == Self.base.rawValue)
    #expect(SidebarView.baseMoveText(try #require(review.lastBaseMove)).hasPrefix("The branch moved onto main at"))

    // A repository pinned elsewhere, as before the window re-pins, is not checked again.
    movedBase.setValue(nil)
    await review.checkBaseMoved(in: repository)
    #expect(review.review?.base == newBase.rawValue)
  }
}

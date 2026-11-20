import Dependencies
import DependenciesTestSupport
import Foundation
import Git
import Testing

@testable import ReviewStore

/// Mark as Reviewed closes a checkpoint round, which sends nothing and changes since start from (issue #63).
extension ReviewOperationsTests {
  @Test func aCheckpointLeavesDraftsAndOpenThreadsWaiting() async throws {
    let (review, comment) = try await sentComment()
    _ = try await store.reply(to: comment.id, body: "Call it total.", by: .user)
    let draft = try await store.addComment(.review, body: "Also the tests.", to: review)
    let tree = ObjectID("4444444444444444444444444444444444444444")

    let checkpoint = try await store.markReviewed(
      review.id, headCommit: "abc", record: ReviewStore.RoundRecord(snapshot: SnapshotResult(tree: tree)))

    #expect(checkpoint.number == 2)
    #expect(checkpoint.checkpoint)
    #expect(!checkpoint.approved)
    #expect(checkpoint.snapshotTree == tree.rawValue)
    // The draft is still a draft, the follow-up still waits, and the open thread stays open.
    #expect(try await store.comment(draft.id).isDraft)
    let followed = try await store.comment(comment.id)
    #expect(followed.status == .open && followed.hasUnsentFollowUp)

    // The next send takes them, as round 3.
    let sent = try await store.send(review.id, headCommit: nil)
    #expect(sent.number == 3)
    #expect(try await store.comment(draft.id).roundID == sent.id)
    #expect(try await store.rounds(of: review.id).map(\.checkpoint) == [false, true, false])
  }

  /// An agent that reads the review picks up the round it was sent, not the checkpoint after it.
  @Test func anAgentPicksUpTheLatestSentRoundNotACheckpoint() async throws {
    let (review, _) = try await sentComment()
    _ = try await store.markReviewed(review.id, headCommit: nil)
    let picked = try await store.markPickedUp(review.id, by: nil)
    #expect(picked?.number == 1)
    let rounds = try await store.rounds(of: review.id)
    #expect(rounds.latestSent?.number == 1)
    #expect(rounds.map { $0.pickedUpAt != nil } == [true, false])
  }

  @Test func aCheckpointCanBeUndoneUntilSomethingHappens() async throws {
    let (review, comment) = try await sentComment()
    let first = try await store.markReviewed(review.id, headCommit: nil)
    #expect(first.checkpointState != nil)
    #expect(try await store.undoCheckpoint(first.id) == false)
    #expect(try await store.rounds(of: review.id).map(\.number) == [1])

    // Not a sent round.
    let sentRound = try #require(try await store.rounds(of: review.id).first)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(sentRound.id) }

    // Not after the agent marks a thread addressed, with no reply and no new timestamp.
    let addressed = try await store.markReviewed(review.id, headCommit: nil)
    _ = try await store.setStatus(.addressed, of: [comment.id], by: .agent(session: nil))
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(addressed.id) }

    // Not after the user resolves it, or after a reply.
    let resolved = try await store.markReviewed(review.id, headCommit: nil)
    _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(resolved.id) }
    let replied = try await store.markReviewed(review.id, headCommit: nil)
    _ = try await store.reply(to: comment.id, body: "One more.", by: .user)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(replied.id) }

    // Not after a comment is deleted, though its row is gone.
    let draft = try await store.addComment(.review, body: "Later.", to: review)
    let deleted = try await store.markReviewed(review.id, headCommit: nil)
    try await store.deleteComment(draft.id)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(deleted.id) }

    // Not once it is no longer the latest round.
    let earlier = try await store.markReviewed(review.id, headCommit: nil)
    _ = try await store.markReviewed(review.id, headCommit: nil)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(earlier.id) }
  }

  /// Undoing the checkpoint that started a review, with nothing else in it, removes the review, so the window
  /// follows HEAD again as before.
  @Test func undoingTheCheckpointThatStartedAReviewRemovesIt() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let round = try await store.markReviewed(review.id, headCommit: nil)
    #expect(try await store.undoCheckpoint(round.id))
    #expect(try await store.draftReview(for: .sample) == nil)

    // One with a comment stays.
    let kept = try await store.startReview(for: .sample, base: sampleBase)
    _ = try await store.addComment(.review, body: "Soon.", to: kept)
    let second = try await store.markReviewed(kept.id, headCommit: nil)
    #expect(try await store.undoCheckpoint(second.id) == false)
    #expect(try await store.draftReview(for: .sample)?.id == kept.id)
  }

  @Test func theNextSendsPromptSaysTheCodeWasAlreadyReviewed() async throws {
    let round = { (number: Int, checkpoint: Bool) in
      Round(id: RoundID(Int64(number)), reviewID: ReviewID(1), number: number, sentAt: Date(), checkpoint: checkpoint)
    }
    let rounds = [round(1, false), round(2, true), round(3, true), round(4, false)]
    // Round 4 is the first send after the checkpoints, and names the latest.
    #expect(AgentPrompt.checkpoint(before: rounds[3], in: rounds) == 3)
    // A send after round 4 already had it.
    #expect(AgentPrompt.checkpoint(before: round(5, false), in: rounds) == nil)
    // An agent reading the review now sees no checkpoint since the last send; before round 4, it would.
    #expect(AgentPrompt.checkpoint(before: nil, in: rounds) == nil)
    #expect(AgentPrompt.checkpoint(before: nil, in: Array(rounds.prefix(3))) == 3)

    let prompt = AgentPrompt.text(review: ReviewID(2), openComments: 1, checkpoint: 3)
    #expect(prompt.contains("already reviewed the code as it was at round 3"))
    #expect(!AgentPrompt.text(review: ReviewID(2), openComments: 1).contains("already reviewed"))
  }
}

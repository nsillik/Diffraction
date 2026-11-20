import Dependencies
import DependenciesTestSupport
import Foundation
import Git
import Testing

@testable import ReviewStore

/// Mark as Reviewed closes a checkpoint round, which sends nothing and changes since start from (issue #63).
extension ReviewOperationsTests {
  static let later = Date(timeIntervalSince1970: 1_800_000_600)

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
    try await store.undoCheckpoint(first.id)
    #expect(try await store.rounds(of: review.id).map(\.number) == [1])

    // Not a sent round.
    let sentRound = try #require(try await store.rounds(of: review.id).first)
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(sentRound.id) }

    // Not after a reply.
    let second = try await store.markReviewed(review.id, headCommit: nil)
    try await withDependencies { $0.date.now = Self.later } operation: {
      _ = try await store.reply(to: comment.id, body: "One more.", by: .user)
    }
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(second.id) }

    // Not once it is no longer the latest round.
    let third = try await withDependencies { $0.date.now = Self.later.addingTimeInterval(60) } operation: {
      try await store.markReviewed(review.id, headCommit: nil)
    }
    _ = try await withDependencies { $0.date.now = Self.later.addingTimeInterval(120) } operation: {
      try await store.send(review.id, headCommit: nil)
    }
    await #expect(throws: StoreError.self) { try await store.undoCheckpoint(third.id) }
    #expect(try await store.rounds(of: review.id).map(\.checkpoint) == [false, true, true, false])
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

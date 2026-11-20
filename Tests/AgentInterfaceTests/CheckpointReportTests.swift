import Foundation
import Testing

@testable import AgentInterface
@testable import Git
@testable import ReviewStore

/// What an agent reads after the user marks the code reviewed (issue #63).
extension AgentReviewsTests {
  @Test func aCheckpointIsNamedAndTheSentRoundIsPickedUp() async throws {
    let (review, _, _, _) = try await sentReview()
    _ = try await store.markReviewed(review.id, headCommit: nil)
    let agent = reviews()

    let report = try await agent.showReview(review.id)
    #expect(report.round == 1)
    #expect(report.checkpointRound == 2)
    #expect(Render.review(report).contains("- Round 2 · Checkpoint: the user reviewed up to here and asked for nothing."))
    let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    #expect(json.contains(#""checkpoint_round":2"#))
    #expect(try await store.rounds(of: review.id).map { $0.pickedUpAt != nil } == [true, false])

    // Once the next round is sent, it is no longer news.
    _ = try await store.send(review.id, headCommit: nil)
    #expect(try await agent.showReview(review.id).checkpointRound == nil)
  }
}

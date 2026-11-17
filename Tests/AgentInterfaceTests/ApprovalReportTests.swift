import Foundation
import Testing

@testable import AgentInterface
@testable import Git
@testable import ReviewStore

/// What an agent reads after the user replies (issue #36) or approves (issue #37).
extension AgentReviewsTests {
  @Test func theUsersReplyIsTheLatestMessageTheAgentReads() async throws {
    let (_, line, _, _) = try await sentReview()
    let agent = reviews()
    _ = try await agent.reply(to: line.id, body: "It matches the spec.", addressed: true)
    _ = try await store.reply(to: line.id, body: "Let's go back to exact parity.", by: .user)

    let report = try await agent.showReview(nil)
    #expect(report.open.contains(line.id.description))
    let thread = try #require(report.threads.first { $0.id == line.id.description })
    #expect(thread.status == "open")
    #expect(thread.latestFrom == "user")
    #expect(thread.replies.last == ReplyReport(author: "user", body: "Let's go back to exact parity."))

    let markdown = Render.thread(try await agent.showThread(line.id))
    #expect(markdown.contains("The user replied after you. Answer their latest reply, the last message below."))
    #expect(markdown.contains("**Agent reply:**\n> It matches the spec."))
    #expect(markdown.contains("**User reply, latest:**\n> Let's go back to exact parity."))
    #expect(Render.review(report).contains("If the user replied in a thread, answer their latest reply"))
  }

  @Test func anApprovedReviewSaysSoAndAsksForNothing() async throws {
    let (review, line, whole, draft) = try await sentReview()
    let agent = reviews()
    _ = try await agent.markAddressed([line.id, whole.id])
    try await store.deleteComment(draft.id)
    _ = try await store.approve(review.id, headCommit: nil)

    let report = try await agent.showReview(review.id)
    #expect(report.approvedRound == 2)
    #expect(report.open.isEmpty)
    #expect(report.resolved == [line.id.description, whole.id.description])
    let markdown = Render.review(report)
    #expect(markdown.contains("- Approved: the user approved your changes in round 2, with no further changes requested."))
    #expect(markdown.contains("There is nothing to do: the user approved the changes and no comment is open."))
    #expect(!markdown.contains("For each open comment"))

    let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    #expect(json.contains(#""approved_round":2"#))
    let listed = try await agent.listReviews(all: true)
    #expect(listed.first?.approved == true)
    #expect(Render.list(listed).contains("approved"))
  }

  @Test func readingANoteThreadPicksTheApprovalUp() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(try #require(repository.head.commit)))
    let note = try await store.addComment(.review, body: "Looks good, commit it.", to: review)
    _ = try await store.approve(review.id, headCommit: nil)

    let thread = try await reviews().showThread(note.id)

    #expect(thread.status == "open")
    let round = try #require(try await store.rounds(of: review.id).last)
    #expect(round.approved)
    #expect(round.pickedUpBy == "session-1")
  }

  /// A reply after an approval reopens a thread, so the approval no longer stands.
  @Test func anApprovalEndsWhenTheUserReopensAThread() async throws {
    let (review, line, whole, draft) = try await sentReview()
    let agent = reviews()
    _ = try await agent.markAddressed([line.id, whole.id])
    try await store.deleteComment(draft.id)
    _ = try await store.approve(review.id, headCommit: nil)
    #expect(try await agent.showReview(review.id).approvedRound == 2)

    _ = try await store.reply(to: line.id, body: "One more thing.", by: .user)

    let report = try await agent.showReview(review.id)
    #expect(report.approvedRound == nil)
    #expect(report.open == [line.id.description])
    #expect(!Render.review(report).contains("Approved:"))
    #expect(try await agent.listReviews(all: true).first?.approved == false)
  }

  /// The approval's own notes are open by design, and the approval stands with them.
  @Test func anApprovalStandsWithItsOwnNotes() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(try #require(repository.head.commit)))
    _ = try await store.addComment(.review, body: "Commit it.", to: review)
    _ = try await store.approve(review.id, headCommit: nil)

    #expect(try await reviews().showReview(review.id).approvedRound == 1)
  }

  /// A note the agent answered and the user then reopened, by replying, asks for more.
  @Test func anApprovalEndsWhenTheUserReopensItsNote() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(try #require(repository.head.commit)))
    let note = try await store.addComment(.review, body: "Commit it.", to: review)
    _ = try await store.approve(review.id, headCommit: nil)
    _ = try await reviews().reply(to: note.id, body: "Committed.", addressed: true)
    #expect(try await reviews().showReview(review.id).approvedRound == 1)

    _ = try await store.reply(to: note.id, body: "Also push it.", by: .user)

    #expect(try await reviews().showReview(review.id).approvedRound == nil)
  }
}

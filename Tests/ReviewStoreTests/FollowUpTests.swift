import Dependencies
import Foundation
import Testing

@testable import ReviewStore

/// A reply or reopen on a sent thread is feedback the next round sends, and only until it does (issue #46).
extension ReviewOperationsTests {
  @Test func theUsersReplyOrReopenIsAFollowUpUntilTheNextRound() async throws {
    let (review, comment) = try await sentComment()
    let agent = Participant.agent(session: "s")
    // Sending took the draft; nothing new is waiting.
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == false)

    // The agent's messages are not the user's follow-ups.
    _ = try await store.reply(to: comment.id, body: "Which name?", by: agent)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == false)

    // The user's reply in an open thread is one.
    _ = try await store.reply(to: comment.id, body: "Call it total.", by: .user)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == true)

    // The next round sends it.
    _ = try await store.send(review.id, headCommit: nil)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == false)

    // Reopen, with no reply, is one too, and so is the reply that reopens a resolved thread.
    _ = try await store.reply(to: comment.id, body: "Done.", by: agent, setting: .addressed)
    #expect(try await store.setStatus(.open, of: [comment.id], by: .user).first?.hasUnsentFollowUp == true)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == true)
    _ = try await store.send(review.id, headCommit: nil)
    _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == false)
    _ = try await store.reply(to: comment.id, body: "One more thing.", by: .user)
    let reopened = try await store.comment(comment.id)
    #expect(reopened.status == .open && reopened.hasUnsentFollowUp)
  }

  @Test func editingASentCommentIsAFollowUp() async throws {
    let (_, comment) = try await sentComment()
    try await store.editComment(comment.id, body: "Rename this to total.")
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == true)
  }

  @Test func onlyAChangedBodyReopensAResolvedSentComment() async throws {
    let (review, comment) = try await sentComment()
    _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    let resolved = try await store.comment(comment.id)
    let editedAt = resolved.updatedAt.addingTimeInterval(60)
    try await withDependencies {
      $0.date.now = editedAt
    } operation: {
      try await store.editComment(comment.id, body: resolved.body)
      #expect(try await store.comment(comment.id) == resolved)

      try await store.editComment(comment.id, body: "Rename this to total.")
    }
    let edited = try await store.comment(comment.id)
    #expect(edited.body == "Rename this to total.")
    #expect(edited.status == .open && edited.hasUnsentFollowUp)
    #expect(edited.statusChangedAt == editedAt)
    #expect(edited.updatedAt == editedAt)

    _ = try await store.send(review.id, headCommit: nil)
    #expect(try await store.comment(comment.id).hasUnsentFollowUp == false)
  }

  @Test func aReplyToADraftIsNotAFollowUp() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let draft = try await store.addComment(.review, body: "Rename this.", to: review)
    _ = try await store.reply(to: draft.id, body: "And the test.", by: .user)

    try await store.editComment(draft.id, body: "Rename this and the test.")
    // The draft goes with the next round anyway.
    let edited = try await store.comment(draft.id)
    #expect(edited.isDraft && !edited.hasUnsentFollowUp)
    #expect(edited.statusChangedAt == draft.statusChangedAt)
  }
}

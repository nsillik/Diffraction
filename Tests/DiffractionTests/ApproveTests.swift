import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// A user's reply reopens a thread (issue #36), Approve closes a round with nothing more to do (issue #37),
/// and the button that does either never looks ready when it is not (issue #35).
extension WindowReviewModelTests {
  /// A sent file comment, then the agent's reply that marks it addressed.
  func addressedThread(_ review: WindowReviewModel, _ diff: DiffViewModel) async throws -> ThreadModel {
    review.copyPrompt = { _ in }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.canSend }
    await review.sendToAgent { "abc" }
    let thread = try #require(review.threads.first)
    _ = try await store.reply(to: thread.id, body: "Split it in two.", by: .agent(session: nil), setting: .addressed)
    await waitUntil { thread.comment.status == .addressed }
    return thread
  }

  @Test func aReplyToAnAddressedThreadReopensItAndCanBeSent() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await addressedThread(review, diff)
    #expect(!review.hasFeedback)
    #expect(!review.canSend)
    #expect(review.canApprove)

    thread.replyDraft = "Let's go back to exact parity."
    await thread.replyTapped()
    await waitUntil { thread.comment.status == .open }

    #expect(review.hasFeedback)
    #expect(review.canSend)
    #expect(!review.canApprove)
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    await review.sendToAgent { "abd" }
    let saved = try #require(review.review)
    #expect(copied == [AgentPrompt.text(review: saved.id, openComments: 1)])
    #expect(try await store.rounds(of: saved.id).map(\.number) == [1, 2])
  }

  @Test func approvingWithoutNotifyingOnlyRecordsTheRound() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await addressedThread(review, diff)
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }

    await review.sendToAgent(.approval, notifies: false) { "abd" }

    let saved = try #require(review.review)
    let rounds = try await store.rounds(of: saved.id)
    #expect(rounds.map(\.approved) == [false, true])
    #expect(rounds.last?.headCommit == "abd")
    // The round records the diff on screen, so "changes since" starts from what was approved.
    #expect(rounds.last?.snapshotTree == Self.snapshotTree.rawValue)
    #expect(rounds.last?.delivery == nil)
    #expect(review.lastSend == .approvedQuietly(round: 2))
    #expect(copied.isEmpty)
    #expect(sessions.pushes.value.isEmpty)
    await waitUntil { thread.comment.status == .resolved }
    await waitUntil { review.roundSummaries.first?.approved == true }
    #expect(review.roundSummaries.first?.delivery == "Agent not told")
  }

  @Test func approvingWithNoCommentsStartsTheReviewAndTellsTheAgent() async throws {
    // The review holds its diff weakly, as the window owns it.
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    #expect(review.review == nil)
    #expect(!review.hasFeedback)
    await waitUntil { review.canApprove }

    await review.sendToAgent(.approval) { "abc" }

    let saved = try #require(try await store.draftReview(for: review.key))
    #expect(saved.base == Self.base.rawValue)
    #expect(try await store.rounds(of: saved.id).map(\.approved) == [true])
    let prompt = AgentPrompt.approval(review: saved.id, headCommit: "abc", includesUncommitted: true, notes: [])
    #expect(copied == [prompt])
    #expect(review.lastSend == .copied(round: 1, prompt: prompt, reason: .noSession, approval: true))
  }

  @Test func aReviewNoteGoesWithTheApprovalAndIsNamedInThePrompt() async throws {
    // The review holds its diff weakly, as the window owns it.
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    review.commentOnReview()
    let composer = try #require(review.composers.first)
    composer.text = "Looks good, commit and open the PR."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 }
    // A review comment is feedback for Send, and can also go with an approval as its note.
    #expect(review.hasFeedback)
    #expect(review.canApprove)

    await review.sendToAgent(.approval) { "abc" }

    let note = try #require(review.threads.first)
    let saved = try #require(review.review)
    #expect(copied == [AgentPrompt.approval(review: saved.id, headCommit: "abc", includesUncommitted: true, notes: [note.id])])
  }

  @Test func nothingCanBeApprovedWhileFeedbackIsWaiting() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    review.copyPrompt = { _ in }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.canSend }
    // A draft on the code is feedback to send.
    #expect(!review.canApprove)

    await review.sendToAgent(.approval) { "abc" }

    let saved = try #require(review.review)
    #expect(try await store.rounds(of: saved.id).isEmpty)
  }
}

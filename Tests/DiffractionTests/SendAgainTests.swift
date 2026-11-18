import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// After a send, Send to Agent waits for something new, and Review › Send Again repeats the latest round's
/// prompt without a new round (issue #46).
extension WindowReviewModelTests {
  /// The toolbar's button as the window draws it.
  func button(_ review: WindowReviewModel) -> PrimaryReviewButton {
    PrimaryReviewButton(review: review, canApprove: review.canApprove, action: {})
  }

  @Test func afterASendTheButtonWaitsUntilThereIsSomethingNew() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    #expect(!review.isWaitingForAgent)
    #expect(!review.canSendAgain)

    await review.sendToAgent { "abc" }
    await waitUntil { review.rounds.count == 1 }

    // Still Send to Agent, since the thread is open, but disabled and waiting.
    #expect(review.hasFeedback)
    #expect(!review.canSend)
    #expect(review.isWaitingForAgent)
    #expect(review.canSendAgain)
    #expect(button(review).isApprove == false)
    #expect(button(review).isEnabled == false)
    #expect(button(review).isWaiting)

    // A new draft is something new.
    review.commentOnReview()
    let composer = try #require(review.composers.first)
    composer.text = "Also update the docs."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 2 }
    #expect(review.canSend)
    #expect(!review.isWaitingForAgent)
    #expect(!review.canSendAgain)
    #expect(button(review).isEnabled)
  }

  /// #36 still holds: a reply enables Send, whether or not it reopens the thread.
  @Test func aReplyInAnOpenThreadCanBeSent() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }
    let thread = try #require(review.threads.first)

    thread.replyDraft = "Split it by feature, not by type."
    await thread.replyTapped()
    await waitUntil { review.canSend }
    #expect(thread.comment.status == .open)

    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    await review.sendToAgent { "abc" }
    let saved = try #require(review.review)
    #expect(copied == [AgentPrompt.text(review: saved.id, openComments: 1)])
    await waitUntil { review.rounds.count == 2 }
    #expect(!review.canSend)
    #expect(review.isWaitingForAgent)
  }

  @Test func reopeningAnAddressedThreadCanBeSent() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    let thread = try await addressedThread(review, diff)
    #expect(!review.hasFeedback)
    #expect(button(review).isApprove)

    await thread.reopenTapped()
    await waitUntil { thread.comment.status == .open }

    #expect(review.canSend)
    #expect(!review.isWaitingForAgent)
    #expect(button(review).isEnabled)
  }

  @Test func theAgentAddressingEveryThreadTurnsTheButtonIntoApprove() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }

    let thread = try #require(review.threads.first)
    _ = try await store.reply(to: thread.id, body: "Split.", by: .agent(session: nil), setting: .addressed)
    await waitUntil { thread.comment.status == .addressed }

    #expect(!review.isWaitingForAgent)
    #expect(!review.canSendAgain)
    #expect(button(review).isApprove)
    #expect(button(review).isEnabled)
  }

  @Test func sendAgainCopiesTheLatestRoundsPromptWithoutANewRound() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }

    await review.sendAgain()

    let saved = try #require(review.review)
    let prompt = AgentPrompt.text(review: saved.id, openComments: 1)
    #expect(copied == [prompt, prompt])
    #expect(try await store.rounds(of: saved.id).map(\.number) == [1])
    #expect(review.lastSend == .copied(round: 1, prompt: prompt, reason: .noSession, again: true))
    #expect(
      SidebarView.copiedText(round: 1, explanation: "", approval: false, again: true)
        .hasPrefix("Round 1's prompt is on the clipboard again"))
    // Still waiting: nothing new was sent.
    #expect(review.isWaitingForAgent)
  }

  @Test func sendAgainPushesToTheSessionAndRecordsIt() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }
    let saved = try #require(review.review)
    #expect(try await store.rounds(of: saved.id).first?.delivery == .copied)

    // The session started after the first send, so this time the prompt is pushed.
    sessions.live.setValue([FakeSessions.session("here", name: "fix auth")])
    await review.sendAgain()

    #expect(sessions.pushes.value.map(\.text) == [AgentPrompt.text(review: saved.id, openComments: 1)])
    #expect(review.lastSend == .pushed(round: 1, session: "fix auth", again: true))
    let rounds = try await store.rounds(of: saved.id)
    #expect(rounds.map(\.number) == [1])
    #expect(rounds.first?.delivery == .pushed)
    #expect(rounds.first?.deliveredTo == "here")
    #expect(
      SidebarView.pushedText(round: 1, session: "fix auth", state: .sent, again: true)
        == "Round 1 sent again to fix auth.")
  }

  /// An approval's note is a sent thread the agent works on, so Send Again repeats the approval's message.
  @Test func sendAgainRepeatsAnApprovalWithItsNote() async throws {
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
    await waitUntil { review.threads.count == 1 && review.canApprove }
    await review.sendToAgent(.approval) { "abc" }
    await waitUntil { review.isWaitingForAgent }

    await review.sendAgain()

    let saved = try #require(review.review)
    let note = try #require(review.threads.first).id
    let prompt = AgentPrompt.approval(review: saved.id, headCommit: "abc", includesUncommitted: true, notes: [note])
    #expect(copied == [prompt, prompt])
    #expect(review.lastSend == .copied(round: 1, prompt: prompt, reason: .noSession, approval: true, again: true))
  }

  @Test func sendAgainNeedsASentReviewThatIsWaiting() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }

    // Only a draft: nothing was sent to repeat.
    await review.sendAgain()
    #expect(copied.isEmpty)
    #expect(try await store.rounds(of: try #require(review.review).id).isEmpty)
  }
}

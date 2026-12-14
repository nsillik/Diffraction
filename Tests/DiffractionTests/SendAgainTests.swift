import ConcurrencyExtras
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
    #expect(review.agentStatus == "sent in round 1, waiting for the agent")
    #expect(button(review).help.hasPrefix("Sent, and waiting for the agent."))

    // A new draft is something new.
    review.note.text = "Also update the docs."
    await review.note.submitTapped()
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

  /// The agent asked a question and left the thread open, so it is the user's turn, not the agent's.
  @Test func anAnsweredThreadIsTheUsersTurn() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }
    let thread = try #require(review.threads.first)

    _ = try await store.reply(
      to: thread.id, body: "By feature or by type?", by: .agent(session: nil))
    await waitUntil { thread.thread.replies.count == 1 }

    #expect(!review.isWaitingForAgent)
    #expect(review.threadsAnsweredByAgent == [thread.id])
    #expect(review.agentStatus == "the agent answered c1")
    #expect(!review.canSend)
    #expect(!button(review).isWaiting)
    #expect(button(review).help == "The agent replied in c1 and left it open. Reply to send more, or resolve it.")
    // The decision for #46: Send Again stays available while sent threads are open.
    #expect(review.canSendAgain)

    // The user's answer is something new.
    thread.replyDraft = "By feature."
    await thread.replyTapped()
    await waitUntil { review.canSend }
    #expect(review.threadsAnsweredByAgent.isEmpty)
    #expect(review.agentStatus == nil)
  }

  /// With one thread still with the agent and another answered, both are said, and the button waits.
  @Test func answeredAndWaitingThreadsAreBothSaid() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    review.note.text = "Also update the docs."
    await review.note.submitTapped()
    await waitUntil { review.threads.count == 2 }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }

    let first = review.threads[0]
    _ = try await store.reply(to: first.id, body: "By feature or by type?", by: .agent(session: nil))
    await waitUntil { first.thread.replies.count == 1 }
    #expect(review.agentStatus == "sent in round 1, waiting for the agent, the agent answered c1")
    #expect(button(review).isWaiting)

    let second = review.threads[1]
    _ = try await store.reply(to: second.id, body: "Which docs?", by: .agent(session: nil))
    await waitUntil { second.thread.replies.count == 1 }
    #expect(review.agentStatus == "the agent answered c1 and c2")
    #expect(button(review).help == "The agent replied in c1 and c2 and left them open. Reply to send more, or resolve them.")
    #expect(WindowReviewModel.list(["c1", "c2", "c3"]) == "c1, c2, and c3")
  }

  /// Editing a sent comment changes what the agent was asked, so it can be sent.
  @Test func editingASentCommentCanBeSent() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }

    try await store.editComment(try #require(review.threads.first).id, body: "Split it by feature.")
    await waitUntil { review.canSend }
    #expect(!review.isWaitingForAgent)
  }

  @Test func editingAnAddressedCommentEnablesSend() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    let thread = try await addressedThread(review, diff)
    #expect(button(review).isApprove)

    thread.editTapped()
    thread.editDraft = "Split it by feature."
    await thread.saveEditTapped()
    await waitUntil { thread.comment.body == "Split it by feature." }

    #expect(thread.comment.status == .open)
    #expect(review.canSend)
    #expect(!review.canApprove)
    #expect(!button(review).isApprove)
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
    // The round keeps its first pickup, so the footer still says it was sent again.
    #expect(
      SidebarView.pushedText(round: 1, session: "fix auth", state: .pickedUp, again: true)
        == "Round 1 sent again to fix auth.")
    #expect(
      SidebarView.pushedText(round: 1, session: "fix auth", state: .pickedUp) == "Round 1 was picked up by fix auth.")
  }

  @Test(arguments: [Comparison.workingTree, .staged])
  func localApprovalExcludesCommitsMadeDuringSessionChoice(comparison: Comparison) async throws {
    var document = Self.document
    document.comparison.comparison = comparison
    document.comparison.head = comparison == .staged ? .index : .workingTree
    let (review, diff) = make(document: document)
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    review.note.text = "Please open the PR."
    await review.note.submitTapped()
    await waitUntil { review.threads.count == 1 && review.canApprove }

    sessions.live.setValue([FakeSessions.session("a"), FakeSessions.session("b")])
    let head = LockIsolated("abc")
    await review.sendToAgent(.approval) { head.value }
    _ = try #require(review.sessionChoice)
    head.setValue("0123456789abcdef")
    await review.sessionChosen(nil)
    await waitUntil { review.isWaitingForAgent && review.review?.agentTie == .user }
    await review.sendAgain()

    let round = try #require(review.rounds.last)
    #expect(round.headCommit == head.value)
    #expect(round.approvedCommit == nil)
    let prompt = try #require(copied.first)
    let scope = comparison == .staged ? "only the staged changes" : "the working-tree changes"
    #expect(prompt.contains("reviewed \(scope) shown at approval time, and approved them"))
    #expect(!prompt.contains("0123456789ab"))
    #expect(!prompt.contains("up to commit"))
    #expect(copied == [prompt, prompt])
  }

  /// An approval's note is a sent thread the agent works on, so Send Again repeats the approval's message.
  @Test func sendAgainRepeatsAnApprovalWithItsNote() async throws {
    var document = Self.document
    let endpoint = ObjectID(String(repeating: "b", count: 40))
    document.comparison.comparison = .revision("main..topic")
    document.comparison.head = .commit(endpoint)
    let (review, diff) = make(document: document)
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    review.note.text = "Looks good, commit and open the PR."
    await review.note.submitTapped()
    await waitUntil { review.threads.count == 1 && review.canApprove }
    await review.sendToAgent(.approval) { "abc" }
    await waitUntil { review.isWaitingForAgent }

    // The branch moved after approval, and checkout HEAD was never the reviewed endpoint.
    document.comparison.head = .commit(ObjectID(String(repeating: "d", count: 40)))
    diff.replaceDocument(document)
    await review.sendAgain()

    let saved = try #require(review.review)
    let rounds = try await store.rounds(of: saved.id)
    #expect(rounds.count == 1)
    let round = try #require(rounds.first)
    #expect(round.headCommit == "abc")
    #expect(round.approvedCommit == endpoint.rawValue)
    let note = try #require(review.threads.first).id
    let prompt = try #require(copied.first)
    #expect(prompt.contains("up to commit bbbbbbbbbbbb, and approved them"))
    #expect(!prompt.contains("abc"))
    #expect(prompt.contains("They left one note, \(note)."))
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

extension WindowReviewModelTests {
  @Test func incomingAgentThreadWaitsForTheUserAndCanBeAnswered() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    let saved = try await store.startReview(for: review.key, base: Self.base)
    let agent = try temporary.client()
    try await temporary.withRefreshingObservers {
      let comment = try await agent.addComment(
        .lines(path: "a.swift", side: .new, lines: 1...2, content: Self.newText),
        body: "Should tax be rounded?", to: saved, by: .agent(session: "author"))
      await waitUntil { review.threads.first?.id == comment.id }
      let thread = try #require(review.threads.first)
      #expect(thread.canReply && review.draftCount == 0)
      #expect(!review.canSend && !review.canSendAgain && !review.isWaitingForAgent)
      #expect(!review.canApprove)
      #expect(review.agentQuestions == [comment.id])
      #expect(button(review).help.contains("Reply"))
      thread.replyDraft = "Yes, round to cents."
      await thread.replyTapped()
      await waitUntil { review.canSend }
      #expect(review.agentQuestions.isEmpty)
      await review.sendToAgent { "abc" }
      await waitUntil { review.isWaitingForAgent }
      #expect(review.canSendAgain)
      #expect(review.rounds.count == 1)
    }
  }
}

import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// "Send to agent" pushing to Claude Code sessions (see docs/agentic-features.md, "Live push"). Sessions and
/// sockets are fakes: ``FakeSessions`` records pushes and never opens a socket.
extension WindowReviewModelTests {
  /// A review with one draft file comment, ready to send.
  func reviewWithADraft() async throws -> (WindowReviewModel, Task<Void, Never>) {
    let (review, diff) = make()
    // The review holds its diff weakly, so the observer keeps it for the test.
    let observer = Task { [diff] in
      await review.observe()
      _ = diff
    }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.canSend }
    return (review, observer)
  }

  @Test func oneSessionInTheWorktreeIsPushedTo() async throws {
    sessions.live.setValue([
      FakeSessions.session("here", name: "fix auth"), FakeSessions.session("elsewhere", cwd: "/other"),
    ])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.sendToAgent { "abc" }
    let saved = try #require(review.review)
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/here.sock"])
    // The socket must belong to the session's own process.
    #expect(sessions.pushes.value.map(\.pid) == [4242])
    #expect(sessions.pushes.value.first?.text == AgentPrompt.text(review: saved.id, openComments: 1))
    #expect(review.lastSend == .pushed(round: 1, session: "fix auth"))
    let round = try #require(try await store.rounds(of: saved.id).first)
    #expect(round.delivery == .pushed)
    #expect(round.deliveredTo == "here")
    await waitUntil { review.deliveryState == .sent }
  }

  @Test func severalSessionsAskFirstAndRememberTheChoice() async throws {
    sessions.live.setValue([FakeSessions.session("a", active: 1), FakeSessions.session("b", name: "tests", active: 5)])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.sendToAgent { nil }
    let saved = try #require(review.review)
    let choice = try #require(review.sessionChoice)
    #expect(choice.purpose == .send)
    #expect(choice.sessions.map(\.id) == ["b", "a"])
    // Nothing is sent until the user chooses.
    #expect(try await store.rounds(of: saved.id).isEmpty)

    await review.sessionChosen(choice.sessions[0])
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/b.sock"])
    #expect(review.lastSend == .pushed(round: 1, session: "tests"))
    await waitUntil { review.review?.agentSession == "b" && review.review?.agentTie == .user }

    // The next round goes to the chosen session without asking.
    try await followUp(review)
    await review.sendToAgent { nil }
    #expect(review.sessionChoice == nil)
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/b.sock", "/fake/b.sock"])
  }

  @Test func cancellingTheChoiceSendsNothing() async throws {
    sessions.live.setValue([FakeSessions.session("a"), FakeSessions.session("b")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.sendToAgent { nil }
    #expect(review.sessionChoice != nil)
    review.sessionChoiceCancelled()
    #expect(review.sessionChoice == nil)
    #expect(try await store.rounds(of: try #require(review.review).id).isEmpty)
    #expect(sessions.pushes.value.isEmpty)
    #expect(review.canSend)
  }

  /// The session that launched the window is pushed to even when others work in the same worktree.
  @Test func theLaunchingSessionIsPreferred() async throws {
    sessions.live.setValue([FakeSessions.session("other", active: 9), FakeSessions.session("launcher", active: 1)])
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    review.copyPrompt = { _ in }
    review.sessionLaunched(SessionEnvironment(id: "launcher", socketPath: "/fake/handoff.sock"))
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.canSend && review.review?.agentTie == .launch }
    #expect(review.review?.agentSession == "launcher")
    #expect(review.targetDescription == "Session launcher")

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/launcher.sock"])
  }

  /// A session that runs `diffraction` after the user chose does not take the review over.
  @Test func aLaunchAfterTheUsersChoiceChangesNothing() async throws {
    sessions.live.setValue([FakeSessions.session("chosen", active: 1), FakeSessions.session("launcher", active: 9)])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.chooseSessionTapped()
    await review.sessionChosen(try #require(review.sessionChoice?.sessions.first { $0.id == "chosen" }))
    await waitUntil { review.review?.agentSession == "chosen" }

    review.sessionLaunched(SessionEnvironment(id: "launcher"))
    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/chosen.sock"])
    #expect(review.review?.agentTie == .user)

    // Nor when the user chose to copy.
    await review.chooseSessionTapped()
    await review.sessionChosen(nil)
    await waitUntil { review.review?.agentTie == .user && review.review?.agentSession == nil }
    review.sessionLaunched(SessionEnvironment(id: "launcher"))
    try await followUp(review)
    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.count == 1)
    guard case .copied(_, _, .userChoseCopy, _, _)? = review.lastSend else {
      Issue.record("Expected a copy by choice, got \(String(describing: review.lastSend))")
      return
    }
  }

  /// Without a registry entry, the socket the CLI handed off is used.
  @Test func theHandedOffSocketIsTheFallback() async throws {
    let launcher = ClaudeSession(id: "launcher", pid: 4242, cwd: "/project")
    sessions.live.setValue([launcher])
    sessions.installed.setValue(ClaudeVersion([2, 1, 325]))
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    review.sessionLaunched(SessionEnvironment(id: "launcher", socketPath: "/fake/handoff.sock"))
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.canSend && review.review?.agentTie == .launch }

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/handoff.sock"])
  }

  @Test func anUntestedVersionCopiesThePrompt() async throws {
    sessions.live.setValue([FakeSessions.session("here", version: ClaudeVersion([2, 2, 0]))])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.isEmpty)
    #expect(copied.count == 1)
    #expect(review.lastSend == .copied(round: 1, prompt: copied[0], reason: .untestedVersion(ClaudeVersion([2, 2, 0]))))
  }

  @Test func untestedVersionsArePushedWhenTheUserAllowsThem() async throws {
    sessions.live.setValue([FakeSessions.session("here", version: ClaudeVersion([2, 2, 0]))])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    review.allowsUntestedVersions = { true }

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/here.sock"])
  }

  @Test func aFailedPushCopiesThePrompt() async throws {
    sessions.live.setValue([FakeSessions.session("here")])
    sessions.pushError.setValue(InboxError.failed("connect", errno: ECONNREFUSED))
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }

    await review.sendToAgent { nil }
    let reason = CopyReason.pushFailed(InboxError.failed("connect", errno: ECONNREFUSED).errorDescription!)
    #expect(review.lastSend == .copied(round: 1, prompt: copied[0], reason: reason))
    #expect(try await store.rounds(of: try #require(review.review).id).first?.delivery == .copied)
  }

  @Test func sessionsThatCannotBeListedCopyThePrompt() async throws {
    sessions.listError.setValue(AgentSessionsError.listFailed("claude was not found."))
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Hi"
    await composer.submitTapped()
    await waitUntil { review.canSend }

    await review.sendToAgent { nil }
    let reason = CopyReason.sessionsUnavailable(AgentSessionsError.listFailed("claude was not found.").errorDescription!)
    #expect(review.lastSend == .copied(round: 1, prompt: copied[0], reason: reason))
  }

  /// DIFFRACTION_PUSH_ROOT keeps development pushes inside a throwaway folder.
  @Test func thePushRootRefusesOtherSessions() async throws {
    sessions.live.setValue([FakeSessions.session("here")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    review.pushRoot = "/throwaway"

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.isEmpty)
    guard case .copied(_, _, .outsidePushRoot("/project"), _, _)? = review.lastSend else {
      Issue.record("Expected a copy outside the push root, got \(String(describing: review.lastSend))")
      return
    }
  }

  @Test func choosingToCopyIsKeptForTheReview() async throws {
    sessions.live.setValue([FakeSessions.session("here")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.chooseSessionTapped()
    let choice = try #require(review.sessionChoice)
    #expect(choice.purpose == .change)
    #expect(choice.sessions.map(\.id) == ["here"])
    await review.sessionChosen(nil)
    await waitUntil { review.review?.agentTie == .user }
    #expect(review.targetDescription == "Copy Prompt")

    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.isEmpty)
    guard case .copied(_, _, .userChoseCopy, _, _)? = review.lastSend else {
      Issue.record("Expected a copy by choice, got \(String(describing: review.lastSend))")
      return
    }

    // Choosing automatically again pushes to the one session here.
    await review.automaticSessionChosen()
    await waitUntil { review.review?.agentTie == nil }
    try await followUp(review)
    await review.sendToAgent { nil }
    #expect(sessions.pushes.value.map(\.socket) == ["/fake/here.sock"])
  }

  /// After a push, the session is checked until the agent reads the review.
  @Test func theDeliveryStateFollowsTheSession() async throws {
    sessions.live.setValue([FakeSessions.session("here", name: "fix auth")])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }

    await review.sendToAgent { nil }
    await waitUntil { review.deliveryState == .sent }

    sessions.live.setValue([FakeSessions.session("here", status: "waiting", waitingFor: "permission prompt")])
    await clock.advance(by: WindowReviewModel.deliveryPollInterval)
    await waitUntil { review.deliveryState == .waitingOnPermission }

    let saved = try #require(review.review)
    try await store.markPickedUp(saved.id, by: SessionEnvironment(id: "here"))
    await waitUntil { review.deliveryState == .pickedUp }
  }
}

extension WindowReviewModelTests {
  /// The user replies in the review's first thread, which the next round sends (issue #46).
  func followUp(_ review: WindowReviewModel) async throws {
    _ = try await store.reply(to: review.threads[0].id, body: "One more thing.", by: .user)
    await waitUntil { review.canSend }
  }
}

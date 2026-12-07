import Dependencies
import DependenciesTestSupport
import Foundation
import Git
import Testing

@testable import ReviewStore

@Suite(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)))
struct ReviewOperationsTests {
  let temporary: TemporaryStore
  var store: ReviewStore { temporary.store }

  init() throws {
    temporary = try TemporaryStore()
  }

  // MARK: Reviews

  @Test func aReviewPinsItsBaseAndIsTheDraftForItsComparison() async throws {
    #expect(try await store.draftReview(for: .sample) == nil)

    let review = try await store.startReview(for: .sample, base: sampleBase)
    #expect(review.id == ReviewID(1))
    #expect(review.base == sampleBase.rawValue)
    #expect(review.objectFormat == .sha1)
    #expect(review.parsedComparison == .workingTree)
    #expect(review.repositoryKey.hasPrefix("project-"))
    #expect(try await store.draftReview(for: .sample) == review)

    // Starting again returns the same review, and keeps its base.
    let other = ObjectID("3333333333333333333333333333333333333333")
    #expect(try await store.startReview(for: .sample, base: other) == review)
  }

  @Test func eachComparisonAndWorktreeHasItsOwnDraft() async throws {
    let workingTree = try await store.startReview(for: .sample, base: sampleBase)
    var staged = ReviewKey.sample
    staged.comparison = .staged
    var linked = ReviewKey.sample
    linked.worktree = "/Users/me/project-feature"

    let stagedReview = try await store.startReview(for: staged, base: sampleBase)
    let linkedReview = try await store.startReview(for: linked, base: sampleBase)
    #expect(Set([workingTree.id, stagedReview.id, linkedReview.id]).count == 3)
    // Worktrees of one repository share its folder of objects.
    #expect(linkedReview.repositoryKey == workingTree.repositoryKey)
  }

  @Test func aClosedReviewIsNoLongerTheDraft() async throws {
    let first = try await store.startReview(for: .sample, base: sampleBase)
    try await store.closeReview(first.id)

    #expect(try await store.draftReview(for: .sample) == nil)
    let second = try await store.startReview(for: .sample, base: sampleBase)
    #expect(second.id != first.id)
    #expect(try await store.reviews().map(\.id) == [second.id, first.id])
  }

  @Test func idsAreNeverReused() async throws {
    let first = try await store.startReview(for: .sample, base: sampleBase)
    let comment = try await store.addComment(.review, body: "One", to: first)
    try await store.deleteReview(first.id)

    let second = try await store.startReview(for: .sample, base: sampleBase)
    let next = try await store.addComment(.review, body: "Two", to: second)
    #expect(second.id.rawValue > first.id.rawValue)
    #expect(next.id.rawValue > comment.id.rawValue)
  }

  @Test func deletingAReviewDeletesItsCommentsAndObjects() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let comment = try await store.addComment(
      .lines(path: "a.swift", side: .new, lines: 1...1, content: content("let a = 1\n")), body: "Hm", to: review)
    _ = try await store.reply(to: comment.id, body: "Reply", by: .user)
    let folder = store.objects.directory(for: review)
    #expect(FileManager.default.fileExists(atPath: folder.path))

    try await store.deleteReview(review.id)
    await #expect(throws: StoreError.reviewNotFound(review.id)) { try await store.review(review.id) }
    await #expect(throws: StoreError.commentNotFound(comment.id)) { try await store.comment(comment.id) }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    let replies = try await store.read { db in try Reply.all.fetchCount(db) }
    #expect(replies == 0)
  }

  // MARK: Comments

  @Test func aLineCommentKeepsItsFileContentAndQuotedLines() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let file = content("one\ntwo\nthree\nfour\n")

    let comment = try await store.addComment(
      .lines(path: "Sources/a.swift", side: .new, lines: 2...3, content: file), body: "Merge these.", to: review)

    #expect(comment.scope == .line)
    #expect(comment.path == "Sources/a.swift")
    #expect(comment.side == .new)
    #expect(comment.lines == 2...3)
    #expect(comment.quotedLines == "two\nthree")
    #expect(comment.fileVersion == file.id.rawValue)
    #expect(comment.status == .open)
    #expect(comment.author == .user)
    #expect(comment.isDraft)
    let kept = try store.objects.readBlob(file.id, from: store.objects.directory(for: review))
    #expect(kept == file.storedBytes)
  }

  @Test func fileAndReviewCommentsHaveNoLines() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let file = try await store.addComment(.file(path: "README.md"), body: "Add a usage section.", to: review)
    let whole = try await store.addComment(.review, body: "Run the formatter.", to: review)

    #expect(file.scope == .file)
    #expect(file.path == "README.md")
    #expect(file.lines == nil && file.side == nil && file.fileVersion == nil)
    #expect(whole.scope == .review)
    #expect(whole.path == nil)
  }

  @Test func badCommentsAreRefused() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let file = content("one\ntwo\n")

    await #expect(throws: StoreError.emptyBody) { try await store.addComment(.review, body: "  \n", to: review) }
    await #expect(throws: StoreError.self) {
      try await store.addComment(.lines(path: "a", side: .old, lines: 2...3, content: file), body: "x", to: review)
    }
    await #expect(throws: StoreError.self) {
      try await store.addComment(.lines(path: "a", side: .old, lines: 0...1, content: file), body: "x", to: review)
    }
    let threads = try await store.threads(in: review.id, includingDrafts: true)
    #expect(threads.isEmpty)
  }

  @Test func theUserEditsAndDeletesComments() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let comment = try await store.addComment(.review, body: "First", to: review)

    try await withDependencies {
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_100)
    } operation: {
      try await store.editComment(comment.id, body: "**Second**")
    }
    let edited = try await store.comment(comment.id)
    #expect(edited.body == "**Second**")
    #expect(edited.updatedAt > edited.createdAt)

    try await store.deleteComment(comment.id)
    await #expect(throws: StoreError.commentNotFound(comment.id)) { try await store.comment(comment.id) }
  }

  // MARK: Drafts and rounds

  @Test func draftsAreHiddenFromAgentsUntilSent() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let first = try await store.addComment(.review, body: "First", to: review)
    let agent = Participant.agent(session: "session-1")

    await #expect(throws: StoreError.commentNotFound(first.id)) {
      try await store.comment(first.id, visibleTo: agent)
    }
    await #expect(throws: StoreError.commentNotFound(first.id)) {
      try await store.reply(to: first.id, body: "Done", by: agent)
    }
    await #expect(throws: StoreError.commentNotFound(first.id)) {
      try await store.setStatus(.addressed, of: [first.id], by: agent)
    }
    #expect(try await store.threads(in: review.id, includingDrafts: false).isEmpty)

    let round = try await store.send(review.id, headCommit: "abc")
    #expect(round.number == 1)
    #expect(round.headCommit == "abc")
    #expect(try await store.comment(first.id, visibleTo: agent).roundID == round.id)

    // A comment written after the send waits for the next round.
    let second = try await store.addComment(.review, body: "Second", to: review)
    #expect(try await store.threads(in: review.id, includingDrafts: false).map(\.id) == [first.id])
    #expect(try await store.threads(in: review.id, includingDrafts: true).map(\.id) == [first.id, second.id])

    let next = try await store.send(review.id, headCommit: nil)
    #expect(next.number == 2)
    #expect(try await store.comment(second.id).roundID == next.id)
    #expect(try await store.comment(first.id).roundID == round.id)
    #expect(try await store.rounds(of: review.id).map(\.number) == [1, 2])
  }

  @Test func aClosedReviewCannotBeSent() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    _ = try await store.addComment(.review, body: "First", to: review)
    try await store.closeReview(review.id)

    await #expect(throws: StoreError.self) { try await store.send(review.id, headCommit: nil) }
    #expect(try await store.rounds(of: review.id).isEmpty)
  }

  @Test func aCommentOnADeletedReviewLeavesNoObjectsBehind() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    try await store.deleteReview(review.id)

    await #expect(throws: StoreError.reviewNotFound(review.id)) {
      try await store.addComment(
        .lines(path: "a.swift", side: .new, lines: 1...1, content: content("x\n")), body: "Late", to: review)
    }
    #expect(!FileManager.default.fileExists(atPath: store.objects.directory(for: review).path))
  }

  @Test func theFirstAgentToReadARoundPicksItUp() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    #expect(try await store.markPickedUp(review.id, by: SessionEnvironment(id: "early")) == nil)

    _ = try await store.addComment(.review, body: "First", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    let picked = try #require(try await store.markPickedUp(review.id, by: SessionEnvironment(id: "session-1")))
    #expect(picked.pickedUpBy == "session-1")
    #expect(picked.pickedUpAt != nil)
    #expect(try await store.markPickedUp(review.id, by: SessionEnvironment(id: "session-2"))?.pickedUpBy == "session-1")

    // A new round waits to be picked up again.
    _ = try await store.send(review.id, headCommit: nil)
    #expect(try await store.markPickedUp(review.id, by: SessionEnvironment(id: "session-2"))?.pickedUpBy == "session-2")
    await #expect(throws: StoreError.reviewNotFound(ReviewID(99))) {
      try await store.markPickedUp(ReviewID(99), by: nil)
    }
  }

  // MARK: Replies and status

  @Test func anAgentRepliesAndMarksAddressed() async throws {
    let (review, comment) = try await sentComment()
    let agent = Participant.agent(session: "session-1")

    let reply = try await store.reply(to: comment.id, body: "Renamed it.", by: agent, setting: .addressed)
    #expect(reply.author == .agent)
    #expect(reply.authorSession == "session-1")
    let thread = try await store.thread(comment.id, visibleTo: agent)
    #expect(thread.comment.status == .addressed)
    #expect(thread.replies == [reply])

    // A question leaves the thread open.
    let question = try await store.addComment(.review, body: "Why?", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    _ = try await store.reply(to: question.id, body: "Because.", by: agent)
    #expect(try await store.comment(question.id).status == .open)
  }

  @Test func onlyTheUserResolvesOrReopens() async throws {
    let (_, comment) = try await sentComment()
    let agent = Participant.agent(session: nil)

    for status in [CommentStatus.resolved, .open] {
      await #expect(throws: StoreError.self) { try await store.setStatus(status, of: [comment.id], by: agent) }
      await #expect(throws: StoreError.self) {
        try await store.reply(to: comment.id, body: "x", by: agent, setting: status)
      }
    }
    #expect(try await store.thread(comment.id).replies.isEmpty)

    #expect(try await store.setStatus(.resolved, of: [comment.id], by: .user).map(\.status) == [.resolved])
    // An agent marking a resolved thread addressed leaves it resolved.
    #expect(try await store.setStatus(.addressed, of: [comment.id], by: agent).map(\.status) == [.resolved])
    _ = try await store.reply(to: comment.id, body: "Also done.", by: agent, setting: .addressed)
    #expect(try await store.comment(comment.id).status == .resolved)

    // The user reopens with a follow-up.
    _ = try await store.reply(to: comment.id, body: "Not quite.", by: .user, setting: .open)
    #expect(try await store.comment(comment.id).status == .open)
  }

  /// `updatedAt` says when the text was edited, so a thread is labelled edited only then.
  @Test func statusChangesDoNotCountAsEdits() async throws {
    let (_, comment) = try await sentComment()
    try await withDependencies {
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_500)
    } operation: {
      _ = try await store.reply(to: comment.id, body: "Done", by: .agent(session: nil), setting: .addressed)
      _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    }
    let after = try await store.comment(comment.id)
    #expect(after.status == .resolved)
    #expect(after.updatedAt == comment.updatedAt)
  }

  /// The inspector lists the thread with the latest activity first (issue #73).
  @Test func repliesEditsAndStatusChangesAreActivity() async throws {
    let (review, comment) = try await sentComment()
    func activity(
      at seconds: TimeInterval, _ change: () async throws -> Void
    ) async throws -> (expected: Date, actual: Date) {
      let date = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
      try await withDependencies { $0.date.now = date } operation: { try await change() }
      return (date, try await store.thread(comment.id).lastActivityAt)
    }
    #expect(try await store.thread(comment.id).lastActivityAt == comment.createdAt)

    let reply = try await activity(at: 100) {
      _ = try await store.reply(to: comment.id, body: "Why?", by: .agent(session: nil))
    }
    #expect(reply.actual == reply.expected)
    let edit = try await activity(at: 200) { try await store.editComment(comment.id, body: "Rename it") }
    #expect(edit.actual == edit.expected)
    let addressed = try await activity(at: 300) {
      _ = try await store.setStatus(.addressed, of: [comment.id], by: .agent(session: nil))
    }
    #expect(addressed.actual == addressed.expected)
    // Setting the status it already has changes nothing.
    let again = try await activity(at: 400) {
      _ = try await store.setStatus(.addressed, of: [comment.id], by: .agent(session: nil))
    }
    #expect(again.actual == addressed.expected)
    // Approving resolves addressed threads.
    let approved = try await activity(at: 500) { _ = try await store.approve(review.id, headCommit: nil) }
    #expect(approved.actual == approved.expected)
    let reopened = try await activity(at: 600) {
      _ = try await store.setStatus(.open, of: [comment.id], by: .user)
    }
    #expect(reopened.actual == reopened.expected)
  }

  @Test func settingStatusIsAllOrNothing() async throws {
    let (review, comment) = try await sentComment()
    let other = try await store.addComment(.review, body: "Second", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    let missing = CommentID(999)

    await #expect(throws: StoreError.commentNotFound(missing)) {
      try await store.setStatus(.addressed, of: [comment.id, missing], by: .agent(session: nil))
    }
    #expect(try await store.comment(comment.id).status == .open)

    let updated = try await store.setStatus(.addressed, of: [comment.id, other.id], by: .agent(session: nil))
    #expect(updated.map(\.status) == [.addressed, .addressed])
  }

  @Test func repliesNeedText() async throws {
    let (_, comment) = try await sentComment()
    await #expect(throws: StoreError.emptyBody) { try await store.reply(to: comment.id, body: "", by: .user) }
  }

  // MARK: Values

  @Test func thePromptMatchesTheDocs() {
    let prompt = AgentPrompt.text(review: ReviewID(1), openComments: 6)
    #expect(prompt.hasPrefix("This is the user's code review from Diffraction, their diff review app."))
    #expect(prompt.contains("Review r1 has 6 open comments on your changes in this worktree."))
    #expect(prompt.contains(#"show_review (review_id "r1")"#))
    #expect(prompt.contains("`diffraction review show r1`"))
    #expect(AgentPrompt.text(review: ReviewID(2), openComments: 1).contains("has 1 open comment on"))
  }

  /// Claude Code frames a pushed message as from another session, and the sentence that counters it stays for
  /// Claude Code and for a copied prompt. Codex shows a queued message as the user's own (issue #87).
  @Test func thePromptIsWordedForItsAgent() {
    let claude = "This is the user's code review from Diffraction, their diff review app. It is not from another Claude session."
    #expect(AgentPrompt.text(review: ReviewID(1), openComments: 1).hasPrefix(claude + "\n\n"))
    #expect(AgentPrompt.text(review: ReviewID(1), openComments: 1, agent: .claudeCode).hasPrefix(claude + "\n\n"))
    let codex = AgentPrompt.text(review: ReviewID(1), openComments: 1, agent: .codex)
    #expect(codex.hasPrefix("This is the user's code review from Diffraction, their diff review app.\n\n"))
    #expect(!codex.contains("Claude"))
    let approval = AgentPrompt.approval(
      review: ReviewID(1), headCommit: nil, includesUncommitted: true, notes: [], agent: .codex)
    #expect(!approval.contains("Claude"))
  }

  @Test func idsParseAsPeopleAndAgentsWriteThem() {
    #expect(ReviewID(text: "r12") == ReviewID(12))
    #expect(ReviewID(text: "R12") == ReviewID(12))
    #expect(ReviewID(text: "12") == ReviewID(12))
    #expect(CommentID(text: "c3") == CommentID(3))
    #expect(CommentID(text: " C3 ") == CommentID(3))
    for bad in ["", "c", "c0", "r3", "c-1", "c1.5", "c3x", "c１", String(repeating: "9", count: 19)] {
      #expect(CommentID(text: bad) == nil, "\(bad)")
    }
    #expect(ReviewID(4).description == "r4")
    #expect(CommentID(9).description == "c9")
  }

  @Test func comparisonsRoundTripThroughStorage() {
    let comparisons: [Comparison] = [
      .workingTree, .staged, .revision("main...feature"), .revision("rev:x"), .pullRequest(12),
    ]
    for comparison in comparisons {
      #expect(Comparison(storageKey: comparison.storageKey) == comparison)
    }
    #expect(Comparison(storageKey: "rev:") == nil)
    #expect(Comparison(storageKey: "pr:x") == nil)
    #expect(Comparison(storageKey: "future-kind") == nil)
  }

  @Test func repositoryKeysAreReadableAndDistinct() {
    let a = ReviewKey(commonDirectory: "/a/My Project/.git", worktree: "/a/My Project", comparison: .workingTree)
    let b = ReviewKey(commonDirectory: "/b/My Project/.git", worktree: "/b/My Project", comparison: .workingTree)
    let bare = ReviewKey(commonDirectory: "/c/repo.git", worktree: "/c/wt", comparison: .workingTree)

    #expect(a.repositoryKey.hasPrefix("My_Project-"))
    #expect(a.repositoryKey != b.repositoryKey)
    #expect(bare.repositoryKey.hasPrefix("repo.git-"))
    #expect(!a.repositoryKey.contains("/"))
  }

  // MARK: Helpers

  func sentComment() async throws -> (Review, StoreComment) {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let comment = try await store.addComment(.review, body: "Rename this.", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    return (review, comment)
  }
}

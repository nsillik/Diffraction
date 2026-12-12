import Dependencies
import DependenciesTestSupport
import Foundation
import GRDB
import Git
import Testing

@testable import ReviewStore

/// A user's reply reopens a thread (issue #36), and Approve closes a round that asks for nothing more
/// (issue #37).
extension ReviewOperationsTests {
  @Test func theUsersReplyReopensAnAddressedOrResolvedThread() async throws {
    let (_, comment) = try await sentComment()
    let agent = Participant.agent(session: "s")
    _ = try await store.reply(to: comment.id, body: "Done.", by: agent, setting: .addressed)

    _ = try await store.reply(to: comment.id, body: "Let's go back to exact parity.", by: .user)
    #expect(try await store.comment(comment.id).status == .open)

    _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    _ = try await store.reply(to: comment.id, body: "One more thing.", by: .user)
    #expect(try await store.comment(comment.id).status == .open)

    // The agent's reply never reopens, and a reply that names a status keeps it.
    _ = try await store.reply(to: comment.id, body: "Done again.", by: agent, setting: .addressed)
    _ = try await store.reply(to: comment.id, body: "Thanks.", by: agent)
    #expect(try await store.comment(comment.id).status == .addressed)
    _ = try await store.reply(to: comment.id, body: "Closing.", by: .user, setting: .resolved)
    #expect(try await store.comment(comment.id).status == .resolved)

    // The latest message is the last reply, so an agent reading the thread answers it.
    let thread = try await store.thread(comment.id, visibleTo: agent)
    #expect(thread.replies.map(\.body).last == "Closing.")
  }

  @Test func approvingClosesARoundThatAsksForNothingMore() async throws {
    let (review, comment) = try await sentComment()
    _ = try await store.reply(to: comment.id, body: "Done.", by: .agent(session: nil), setting: .addressed)
    let tree = ObjectID("4444444444444444444444444444444444444444")

    let round = try await store.approve(
      review.id, headCommit: "abc",
      record: ReviewStore.RoundRecord(snapshot: SnapshotResult(tree: tree)))

    #expect(round.number == 2)
    #expect(round.approved)
    #expect(round.snapshotTree == tree.rawValue)
    #expect(round.headCommit == "abc")
    // The agent's work is accepted: addressed threads are resolved.
    #expect(try await store.comment(comment.id).status == .resolved)
    #expect(try await store.rounds(of: review.id).map(\.approved) == [false, true])

    // The next round asks for changes again.
    _ = try await store.addComment(.review, body: "One more thing.", to: review)
    #expect(try await store.send(review.id, headCommit: nil).approved == false)
  }

  @Test func aReviewNoteGoesWithTheApproval() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let note = try await store.addComment(.review, body: "Looks good, commit and open the PR.", to: review)

    let round = try await store.approve(review.id, headCommit: nil)

    let sent = try await store.comment(note.id)
    #expect(sent.roundID == round.id)
    #expect(sent.status == .open)
    #expect(round.approved)
  }

  @Test func approvingNeedsNothingOpenOrDraftedOnTheCode() async throws {
    let (review, comment) = try await sentComment()
    await #expect(throws: StoreError.self) { try await store.approve(review.id, headCommit: nil) }

    _ = try await store.setStatus(.resolved, of: [comment.id], by: .user)
    _ = try await store.addComment(.file(path: "README.md"), body: "Add usage.", to: review)
    await #expect(throws: StoreError.self) { try await store.approve(review.id, headCommit: nil) }
    #expect(try await store.rounds(of: review.id).count == 1)

    try await store.closeReview(review.id)
    await #expect(throws: StoreError.self) { try await store.approve(review.id, headCommit: nil) }
  }

  var approvalRound: Round {
    Round(
      id: RoundID(1), reviewID: ReviewID(3), number: 1, sentAt: .distantPast,
      headCommit: "0123456789abcdef", approved: true)
  }

  @Test func stagedApprovalCoversOnlyTheIndexEvenWithoutHEAD() {
    var round = approvalRound
    for head in [round.headCommit, nil] {
      round.headCommit = head
      let prompt = AgentPrompt.approval(round: round, comparison: .staged, notes: [])
      #expect(prompt.contains("reviewed only the staged changes shown at approval time, and approved them"))
      #expect(!prompt.contains("uncommitted"))
      #expect(!prompt.contains("up to commit"))
    }
  }

  @Test func migrationThirteenPreservesHEADWithoutGuessingTheApprovedRevision() async throws {
    let location = StoreLocation(directory: temporaryFolder("ApprovalMigration"))
    defer { try? FileManager.default.removeItem(at: location.directory) }
    try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
    let pool = try DatabasePool(path: location.databaseURL.path)
    do {
      try Schema.migrator().migrate(pool, upTo: "12: session agents")
      try await pool.write { db in
        try db.execute(
          sql: """
            INSERT INTO reviews (id, repositoryKey, commonDirectory, worktree, comparison, base, objectFormat, createdAt)
            VALUES (1, 'project', '/project/.git', '/project', 'rev:main..topic', 'abc', 'sha1', '2026-11-16 00:00:00.000');
            INSERT INTO rounds (reviewID, number, sentAt, headCommit, approved)
            VALUES (1, 1, '2026-11-16 00:00:00.000', '0123456789abcdef', 1);
            """)
      }
    } catch {
      try? pool.close()
      throw error
    }
    try pool.close()

    let migrated = try ReviewStore.open(at: location, role: .app)
    defer {
      do {
        try migrated.database.close()
      } catch {
        Issue.record(error)
      }
    }
    let round = try #require(try await migrated.rounds(of: ReviewID(1)).first)
    #expect(round.approved)
    #expect(round.headCommit == "0123456789abcdef")
    #expect(round.approvedCommit == nil)
    let prompt = AgentPrompt.approval(round: round, comparison: .revision("main..topic"), notes: [])
    #expect(prompt.contains("reviewed the changes in this comparison"))
    #expect(!prompt.contains("0123456789ab"))
  }

  @Test func theApprovalPromptSaysWhatWasApproved() {
    let plain = AgentPrompt.approval(
      round: approvalRound, comparison: .workingTree, notes: [])
    #expect(plain.hasPrefix("This is the user's code review from Diffraction, their diff review app."))
    #expect(
      plain.contains(
        "The user reviewed the working-tree changes shown at approval time, and approved them in review r3, with no further changes requested."
      ))
    #expect(plain.contains("There is nothing to do for this review."))

    var round = approvalRound
    round.approvedCommit = "fedcba"
    let range = AgentPrompt.approval(round: round, comparison: .revision("main..topic"), notes: [CommentID(9)])
    #expect(range.contains("your changes up to commit fedcba, and approved them"))
    #expect(range.contains(#"They left one note, c9. Read it with the diffraction MCP tool show_thread (comment_id "c9")"#))
    #expect(range.contains("`diffraction thread show c9`"))
    #expect(!range.contains("nothing to do"))
  }

  @Test func severalNotesAreNamedAndReadTogether() {
    let prompt = AgentPrompt.approval(
      round: approvalRound, comparison: .revision("topic"), notes: [CommentID(4), CommentID(5), CommentID(7)])
    #expect(prompt.contains(#"They left notes, c4, c5 and c7. Read them with the diffraction MCP tool show_review (review_id "r3")"#))
    #expect(prompt.contains("`diffraction review show r3`"))
  }
}

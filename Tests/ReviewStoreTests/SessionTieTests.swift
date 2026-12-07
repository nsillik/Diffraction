import Dependencies
import DependenciesTestSupport
import Foundation
import GRDB
import Git
import Testing

@testable import ReviewStore

/// Which agent session a review is tied to, and how each round was delivered.
@Suite(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)))
struct SessionTieTests {
  let temporary: TemporaryStore
  var store: ReviewStore { temporary.store }
  let launcher = SessionEnvironment(id: "launcher", socketPath: "/tmp/cc-socks/1.sock", configDirectory: "/c")

  init() throws {
    temporary = try TemporaryStore()
  }

  @Test func theLaunchingSessionTiesANewReview() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase, launchedBy: launcher)
    #expect(review.agentSession == "launcher")
    #expect(review.agentTie == .launch)
    #expect(try await store.agentSession("launcher") == AgentSession(launcher, seenAt: Date(timeIntervalSince1970: 1_800_000_000)))
    // An existing review is returned as it is.
    let again = try await store.startReview(for: .sample, base: sampleBase, launchedBy: SessionEnvironment(id: "other"))
    #expect(again == review)
  }

  @Test func theFirstReaderTiesAnUntiedReview() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    _ = try await store.addComment(.review, body: "First", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    let reader = SessionEnvironment(id: "reader", socketPath: "/tmp/cc-socks/2.sock")
    try await store.markPickedUp(review.id, by: reader)
    try await store.markPickedUp(review.id, by: SessionEnvironment(id: "second"))

    let tied = try await store.review(review.id)
    #expect(tied.agentSession == "reader")
    #expect(tied.agentTie == .reader)
    #expect(try await store.agentSession("reader")?.socketPath == "/tmp/cc-socks/2.sock")
    // A later reader is recorded but does not take the review over.
    #expect(try await store.agentSession("second") != nil)
  }

  @Test func aReaderDoesNotReplaceTheLaunchingSessionOrTheUsersChoice() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase, launchedBy: launcher)
    _ = try await store.addComment(.review, body: "First", to: review)
    _ = try await store.send(review.id, headCommit: nil)
    try await store.markPickedUp(review.id, by: SessionEnvironment(id: "reader"))
    #expect(try await store.review(review.id).agentSession == "launcher")

    // The user chose to copy: still no reader takes it.
    try await store.tie(review.id, to: nil, by: .user)
    try await store.markPickedUp(review.id, by: SessionEnvironment(id: "reader"))
    let copied = try await store.review(review.id)
    #expect(copied.agentSession == nil)
    #expect(copied.agentTie == .user)

    // Untied, the next reader ties it.
    try await store.tie(review.id, to: launcher, by: nil)
    #expect(try await store.review(review.id).agentTie == nil)
    #expect(try await store.review(review.id).agentSession == nil)
    _ = try await store.send(review.id, headCommit: nil)
    try await store.markPickedUp(review.id, by: SessionEnvironment(id: "reader"))
    #expect(try await store.review(review.id).agentSession == "reader")
  }

  /// A session that runs `diffraction` never replaces the user's choice: a session, or copying.
  @Test func aLaunchDoesNotReplaceTheUsersChoice() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    try await store.tie(review.id, to: nil, by: .user)
    #expect(try await store.tie(review.id, to: launcher, by: .launch) == false)
    #expect(try await store.review(review.id).agentTie == .user)
    #expect(try await store.review(review.id).agentSession == nil)

    try await store.tie(review.id, to: SessionEnvironment(id: "chosen"), by: .user)
    #expect(try await store.tie(review.id, to: launcher, by: .launch) == false)
    #expect(try await store.review(review.id).agentSession == "chosen")

    // A launch does replace a reader or another launch.
    try await store.tie(review.id, to: SessionEnvironment(id: "reader"), by: .reader)
    #expect(try await store.tie(review.id, to: launcher, by: .launch))
    #expect(try await store.review(review.id).agentSession == "launcher")
    #expect(try await store.tie(review.id, to: SessionEnvironment(id: "second"), by: .launch))
    #expect(try await store.review(review.id).agentSession == "second")
  }

  /// A session that reports less later keeps what it reported before.
  @Test func recordingASessionAgainKeepsItsSocket() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    try await store.tie(review.id, to: launcher, by: .user)
    try await store.tie(review.id, to: SessionEnvironment(id: "launcher"), by: .launch)
    let known = try #require(try await store.agentSession("launcher"))
    #expect(known.socketPath == "/tmp/cc-socks/1.sock")
    #expect(known.configDirectory == "/c")
    await #expect(throws: StoreError.reviewNotFound(ReviewID(99))) {
      try await store.tie(ReviewID(99), to: nil, by: .user)
    }
  }

  @Test func aRoundRecordsHowItWasDelivered() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    _ = try await store.addComment(.review, body: "First", to: review)
    let first = try await store.send(review.id, headCommit: nil)
    try await store.recordDelivery(.pushed, of: first.id, to: "s1")
    let second = try await store.send(review.id, headCommit: nil)
    try await store.recordDelivery(.copied, of: second.id, to: nil)
    let rounds = try await store.rounds(of: review.id)
    #expect(rounds.map(\.delivery) == [.pushed, .copied])
    #expect(rounds.map(\.deliveredTo) == ["s1", nil])
  }

  /// Path lists are stored as compact JSON in every build, and read back.
  @Test func aRoundStoresItsPathsCompactly() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let round = try await store.send(
      review.id, headCommit: nil,
      record: ReviewStore.RoundRecord(
        snapshot: SnapshotResult(tree: ObjectID(String(repeating: "e", count: 40)), contentNotKept: []),
        changedAfterViewing: ["a.swift", "b/c d.txt"], changedAfterViewingUnknown: true))
    let stored = try await store.database.read { db in
      try String.fetchAll(
        db, sql: "SELECT contentNotKept FROM rounds WHERE id = ? UNION ALL SELECT changedAfterViewing FROM rounds WHERE id = ?",
        arguments: [round.id.rawValue, round.id.rawValue])
    }
    #expect(stored == ["[]", #"["a.swift","b\/c d.txt"]"#])
    let read = try #require(try await store.rounds(of: review.id).first)
    #expect(read.changedAfterViewing == ["a.swift", "b/c d.txt"])
    #expect(read.changedAfterViewingUnknown)
  }

  @Test func theWindowSeesRoundsAndTheTiedSession() async throws {
    let review = try await store.startReview(for: .sample, base: sampleBase, launchedBy: launcher)
    _ = try await store.addComment(.review, body: "First", to: review)
    _ = try await store.send(review.id, headCommit: "abc")
    var first: ReviewSnapshot?
    for try await snapshot in store.observeReview(for: .sample) {
      first = snapshot
      break
    }
    let snapshot = try #require(first)
    #expect(snapshot.rounds.map(\.number) == [1])
    #expect(snapshot.session?.id == "launcher")
    #expect(snapshot.session?.socketPath == "/tmp/cc-socks/1.sock")
  }

  /// A database from milestone 2 keeps its reviews, and gains the new columns empty.
  @Test func migrationTwoKeepsMilestoneTwoData() async throws {
    let location = StoreLocation(directory: temporaryFolder("SessionTieMigration"))
    defer { try? FileManager.default.removeItem(at: location.directory) }
    try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
    let pool = try DatabasePool(path: location.databaseURL.path)
    try Schema.migrator().migrate(pool, upTo: "1: reviews, rounds, comments, and replies")
    try await pool.write { db in
      try db.execute(
        sql: """
          INSERT INTO reviews (repositoryKey, commonDirectory, worktree, comparison, base, objectFormat, createdAt)
          VALUES ('k', '/r/.git', '/r', 'worktree', ?, 'sha1', '2026-11-15 00:00:00.000');
          INSERT INTO rounds (reviewID, number, sentAt, pickedUpBy) VALUES (1, 1, '2026-11-15 00:00:00.000', 'old');
          """, arguments: [sampleBase.rawValue])
    }
    try pool.close()

    let migrated = try ReviewStore.open(at: location, role: .app)
    let review = try await migrated.review(ReviewID(1))
    #expect(review.worktree == "/r")
    #expect(review.agentSession == nil)
    #expect(review.agentTie == nil)
    let rounds = try await migrated.rounds(of: review.id)
    #expect(rounds.map(\.pickedUpBy) == ["old"])
    #expect(rounds.map(\.delivery) == [nil])
  }

  /// Every session recorded before Codex was known is Claude Code's (issue #87).
  @Test func migrationTwelveKeepsSessionsAsClaudeCodes() async throws {
    let location = StoreLocation(directory: temporaryFolder("SessionAgentMigration"))
    defer { try? FileManager.default.removeItem(at: location.directory) }
    try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
    let pool = try DatabasePool(path: location.databaseURL.path)
    try Schema.migrator().migrate(pool, upTo: "11: status changes")
    try await pool.write { db in
      try db.execute(
        sql: """
          INSERT INTO agentSessions (id, socketPath, configDirectory, seenAt)
          VALUES ('old', '/tmp/cc-socks/1.sock', NULL, '2026-11-16 00:00:00.000');
          """)
    }
    try pool.close()

    let migrated = try ReviewStore.open(at: location, role: .app)
    let old = try #require(try await migrated.agentSession("old"))
    #expect(old.agent == .claudeCode)
    #expect(old.socketPath == "/tmp/cc-socks/1.sock")
  }

  /// A Codex session is recorded with its agent, and a later report from it keeps it.
  @Test func aCodexSessionIsRecordedWithItsAgent() async throws {
    let codex = SessionEnvironment(agent: .codex, id: "01a24d36-2633", configDirectory: "/codex-home")
    let review = try await store.startReview(for: .sample, base: sampleBase, launchedBy: codex)
    #expect(review.agentSession == "01a24d36-2633")
    let known = try #require(try await store.agentSession("01a24d36-2633"))
    #expect(known.agent == .codex)
    #expect(known.environment == codex)

    // The first reader of an untied review is tied with its agent too.
    let otherKey = ReviewKey(commonDirectory: "/Users/me/other/.git", worktree: "/Users/me/other", comparison: .workingTree)
    let other = try await store.startReview(for: otherKey, base: sampleBase)
    _ = try await store.addComment(.review, body: "First", to: other)
    _ = try await store.send(other.id, headCommit: nil)
    let reader = SessionEnvironment(agent: .codex, id: "01a24d36-reader")
    try await store.markPickedUp(other.id, by: reader)
    #expect(try await store.review(other.id).agentTie == .reader)
    #expect(try await store.agentSession("01a24d36-reader")?.agent == .codex)

    // A later report that names only the id, which defaults to Claude Code, keeps the recorded agent.
    try await store.tie(other.id, to: SessionEnvironment(id: "01a24d36-reader"), by: .user)
    #expect(try await store.agentSession("01a24d36-reader")?.agent == .codex)
  }
}

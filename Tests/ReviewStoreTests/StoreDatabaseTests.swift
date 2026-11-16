import Dependencies
import DependenciesTestSupport
import Foundation
import GRDB
import SQLiteData
import Testing

@testable import ReviewStore

/// Opening the database, schema checks, and the rules for several processes (see docs/tech-stack.md,
/// "Cross-process changes"). A second `ReviewStore` on the same file stands in for another process: it has its
/// own connections, and SQLite locks between them as it does between processes.
@Suite(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)), .timeLimit(.minutes(1)))
struct StoreDatabaseTests {
  @Test func onlyTheAppCreatesTheDatabase() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("ReviewStoreTests-\(UUID().uuidString)", isDirectory: true)
    let location = StoreLocation(directory: directory)

    #expect(throws: StoreError.noDatabase(location.databaseURL.path)) {
      try ReviewStore.open(at: location, role: .client)
    }
    #expect(!FileManager.default.fileExists(atPath: location.databaseURL.path))

    _ = try ReviewStore.open(at: location, role: .app)
    let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
    _ = try ReviewStore.open(at: location, role: .client)
  }

  @Test func theDatabaseUsesWriteAheadLoggingAndRecordsItsVersion() async throws {
    let store = try TemporaryStore().store
    let (mode, version) = try await store.database.read { db in
      (try String.fetchOne(db, sql: "PRAGMA journal_mode"), try Int.fetchOne(db, sql: "PRAGMA user_version"))
    }
    #expect(mode == "wal")
    #expect(version == Schema.version)
  }

  @Test func aClientRefusesADatabaseTheAppHasNotMigrated() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("ReviewStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let location = StoreLocation(directory: directory)
    // An empty database, as an older app would leave it before this schema existed.
    _ = try DatabaseQueue(path: location.databaseURL.path)

    #expect(throws: StoreError.schemaTooOld(found: 0, known: Schema.version)) {
      try ReviewStore.open(at: location, role: .client)
    }
  }

  @Test func everyProcessRefusesANewerSchema() async throws {
    let temporary = try TemporaryStore()
    let client = try temporary.client()
    try await temporary.store.database.write { db in try db.execute(sql: "PRAGMA user_version = 99") }

    let newer = StoreError.schemaTooNew(found: 99, known: Schema.version)
    #expect(throws: newer) { try ReviewStore.open(at: temporary.location, role: .app) }
    #expect(throws: newer) { try ReviewStore.open(at: temporary.location, role: .client) }
    // A long-lived process, such as `diffraction mcp`, checks inside every transaction.
    await #expect(throws: newer) { try await client.startReview(for: .sample, base: sampleBase) }
    await #expect(throws: newer) { try await client.reviews() }
    #expect(newer.errorDescription?.contains("Restart the agent session") == true)
  }

  /// GRDB 7 begins a write with `BEGIN IMMEDIATE`, so the write lock is taken before the body runs. A deferred
  /// transaction would take it only at its first write, and could then fail with `SQLITE_BUSY`.
  @Test func writesTakeTheWriteLockWhenTheyBegin() async throws {
    let temporary = try TemporaryStore()
    var configuration = Configuration()
    configuration.busyMode = .immediateError
    let other = try DatabaseQueue(path: temporary.location.databaseURL.path, configuration: configuration)

    let otherResult = try await temporary.store.write { _ in
      // Nothing has been written in this transaction yet.
      Result { try other.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") } }
    }
    guard case let .failure(error as DatabaseError) = otherResult else {
      Issue.record("Another writer began while a write transaction was open.")
      return
    }
    #expect(error.resultCode == .SQLITE_BUSY)
  }

  /// Two processes writing at once wait for each other through the busy timeout, and neither fails.
  @Test func twoWritersDoNotFailEachOther() async throws {
    let temporary = try TemporaryStore()
    let client = try temporary.client()
    let review = try await temporary.store.startReview(for: .sample, base: sampleBase)
    let comment = try await temporary.store.addComment(.review, body: "Start", to: review)
    _ = try await temporary.store.send(review.id, headCommit: nil)

    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 0..<40 {
        let writer = index.isMultiple(of: 2) ? temporary.store : client
        let participant: Participant = index.isMultiple(of: 2) ? .user : .agent(session: "s")
        group.addTask { _ = try await writer.reply(to: comment.id, body: "Reply \(index)", by: participant) }
      }
      try await group.waitForAll()
    }
    #expect(try await client.thread(comment.id).replies.count == 40)
  }

  /// Two windows, or the app and the CLI, starting the same review at once get one review.
  @Test func oneDraftPerComparisonAcrossProcesses() async throws {
    let temporary = try TemporaryStore()
    let client = try temporary.client()

    let ids = try await withThrowingTaskGroup(of: ReviewID.self) { group in
      for index in 0..<20 {
        let store = index.isMultiple(of: 2) ? temporary.store : client
        group.addTask { try await store.startReview(for: .sample, base: sampleBase).id }
      }
      return try await group.reduce(into: Set<ReviewID>()) { $0.insert($1) }
    }
    #expect(ids.count == 1)
  }

  /// A write in one process reaches another process's observed queries through the change signal.
  @Test func anotherProcessesWriteReachesObservedQueries() async throws {
    let temporary = try TemporaryStore()
    let app = temporary.store
    let cli = try temporary.client()
    let review = try await app.startReview(for: .sample, base: sampleBase)
    let comment = try await app.addComment(.review, body: "Please rename this.", to: review)
    _ = try await app.send(review.id, headCommit: nil)

    let observer = app.startRefreshingObservers()
    defer { observer.cancel() }
    let observation = ValueObservation.tracking { db in
      try Reply.where { $0.commentID.eq(comment.id) }.fetchCount(db)
    }
    var counts = observation.values(in: app.database).makeAsyncIterator()
    #expect(try await counts.next() == 0)

    _ = try await cli.reply(to: comment.id, body: "Renamed.", by: .agent(session: "session-1"), setting: .addressed)
    var seen = try await counts.next()
    while seen == 0 { seen = try await counts.next() }
    #expect(seen == 1)
  }

  @Test func signalNamesDependOnTheDatabase() {
    #expect(ChangeSignal(databasePath: "/a/diffraction.sqlite") != ChangeSignal(databasePath: "/b/diffraction.sqlite"))
    #expect(ChangeSignal(databasePath: "/a/diffraction.sqlite").name.hasPrefix("dev.diffraction.review-store.changed."))
  }
}

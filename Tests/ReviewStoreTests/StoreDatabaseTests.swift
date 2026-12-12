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
  @Test func teardownClosesRetainedStoresAndRemovesTheirDirectory() throws {
    func exerciseStore() throws -> (URL, [ReviewStore]) {
      let temporary = try TemporaryStore()
      let stores = [temporary.store, try temporary.client(), try temporary.client()]
      for store in stores {
        _ = try store.database.read { try Schema.userVersion($0) }
      }
      return (temporary.directory.root, stores)
    }

    let (root, stores) = try exerciseStore()
    #expect(!FileManager.default.fileExists(atPath: root.path))
    for store in stores {
      #expect(throws: DatabaseError.self) {
        try store.database.read { try Schema.userVersion($0) }
      }
    }
  }

  @Test func onlyTheAppCreatesTheDatabase() throws {
    let directory = StoreTestDirectory()
    let location = directory.location

    #expect(throws: StoreError.noDatabase(location.databaseURL.path)) {
      try directory.open(.client)
    }
    #expect(!FileManager.default.fileExists(atPath: location.databaseURL.path))

    _ = try directory.open(.app)
    let mode = try FileManager.default.attributesOfItem(atPath: location.directory.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
    _ = try directory.open(.client)
  }

  @Test func theDatabaseUsesWriteAheadLoggingAndRecordsItsVersion() async throws {
    let temporary = try TemporaryStore()
    let store = temporary.store
    let (mode, version) = try await store.database.read { db in
      (try String.fetchOne(db, sql: "PRAGMA journal_mode"), try Int.fetchOne(db, sql: "PRAGMA user_version"))
    }
    #expect(mode == "wal")
    #expect(version == Schema.version)
  }

  @Test func aClientRefusesADatabaseTheAppHasNotMigrated() throws {
    let directory = StoreTestDirectory()
    try FileManager.default.createDirectory(at: directory.location.directory, withIntermediateDirectories: true)
    let location = directory.location
    // An empty database, as an older app would leave it before this schema existed.
    directory.track(try DatabaseQueue(path: location.databaseURL.path))
    try #require(directory.closeDatabases())

    #expect(throws: StoreError.schemaTooOld(found: 0, known: Schema.version)) {
      try directory.open(.client)
    }
  }

  @Test func everyProcessRefusesANewerSchema() async throws {
    let temporary = try TemporaryStore()
    let client = try temporary.client()
    try await temporary.store.database.write { db in try db.execute(sql: "PRAGMA user_version = 99") }

    let newer = StoreError.schemaTooNew(found: 99, known: Schema.version)
    #expect(throws: newer) { try temporary.directory.open(.app) }
    #expect(throws: newer) { try temporary.client() }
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
    temporary.directory.track(other)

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

    try await temporary.withRefreshingObservers {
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
  }

  /// Each scope uses exactly its own columns, whoever writes the row.
  @Test func theSchemaRefusesMalformedComments() async throws {
    let temporary = try TemporaryStore()
    let review = try await temporary.store.startReview(for: .sample, base: sampleBase)
    let columns = #"("reviewID", "scope", "path", "side", "startLine", "endLine", "quotedLines", "fileVersion", "body", "status", "author", "createdAt", "updatedAt")"#
    let malformed = [
      "line comment with no end": "\(review.id.rawValue), 'line', 'a', 'new', 3, NULL, 'x', 'abc', 'b'",
      "line comment with no file version": "\(review.id.rawValue), 'line', 'a', 'new', 3, 3, 'x', NULL, 'b'",
      "line comment with no quoted lines": "\(review.id.rawValue), 'line', 'a', 'new', 3, 3, NULL, 'abc', 'b'",
      "line comment ending before it starts": "\(review.id.rawValue), 'line', 'a', 'new', 3, 2, 'x', 'abc', 'b'",
      "file comment with lines": "\(review.id.rawValue), 'file', 'a', NULL, NULL, 9, NULL, NULL, 'b'",
      "file comment with quoted lines": "\(review.id.rawValue), 'file', 'a', NULL, NULL, NULL, 'x', NULL, 'b'",
      "review comment with a file version": "\(review.id.rawValue), 'review', NULL, NULL, NULL, NULL, NULL, 'zz', 'b'",
      "empty body": "\(review.id.rawValue), 'review', NULL, NULL, NULL, NULL, NULL, NULL, ''",
    ]
    for (name, values) in malformed {
      let sql = "INSERT INTO comments \(columns) VALUES (\(values), 'open', 'user', 'now', 'now')"
      await #expect(throws: DatabaseError.self, "\(name)") {
        try await temporary.store.write { db in try db.execute(sql: sql) }
      }
    }
    // The well-formed versions are accepted.
    try await temporary.store.write { db in
      try db.execute(sql: "INSERT INTO comments \(columns) VALUES (\(review.id.rawValue), 'line', 'a', 'new', 3, 3, 'x', 'abc', 'b', 'open', 'user', 'now', 'now')")
      try db.execute(sql: "INSERT INTO comments \(columns) VALUES (\(review.id.rawValue), 'file', 'a', NULL, NULL, NULL, NULL, 'abc', 'b', 'open', 'user', 'now', 'now')")
    }
  }

  /// A sent comment never turns back into a draft: its round cannot be deleted alone. Deleting the whole
  /// review still removes both.
  @Test func aRoundCannotBeDeletedFromUnderItsComments() async throws {
    let temporary = try TemporaryStore()
    let store = temporary.store
    let review = try await store.startReview(for: .sample, base: sampleBase)
    let comment = try await store.addComment(.review, body: "Sent", to: review)
    let round = try await store.send(review.id, headCommit: nil)

    await #expect(throws: DatabaseError.self) {
      try await store.write { db in try Round.find(round.id).delete().execute(db) }
    }
    #expect(try await store.comment(comment.id).roundID == round.id)

    try await store.deleteReview(review.id)
    let remaining = try await store.read { db in (try Round.all.fetchCount(db), try Comment.all.fetchCount(db)) }
    #expect(remaining == (0, 0))
  }

  @Test func aStoreHasOneLocationWhateverItIsCalled() throws {
    let real = temporaryFolder("ReviewStoreTests")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: real) }
    let link = temporaryFolder("ReviewStoreTests-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    defer { try? FileManager.default.removeItem(at: link) }

    let direct = StoreLocation(directory: real)
    let throughLink = StoreLocation(directory: link)
    let notYetMade = StoreLocation(directory: link.appendingPathComponent("a/../b"))
    #expect(direct == throughLink)
    #expect(direct.databaseURL.path.hasPrefix("/private/"))
    #expect(notYetMade.directory.path == direct.directory.appendingPathComponent("b").path)
    #expect(
      ChangeSignal(databasePath: direct.databaseURL.path) == ChangeSignal(databasePath: throughLink.databaseURL.path))
  }

  @Test func theConnectionOpensOnceAndRetriesAfterAFailure() async throws {
    let directory = StoreTestDirectory()
    let location = directory.location
    let client = ReviewStoreConnection(location: location, role: .client)

    // No database yet, so the client cannot open it.
    await #expect(throws: StoreError.noDatabase(location.databaseURL.path)) { try await client.store() }
    #expect(await client.openStore == nil)

    // Once the app has made it, the next request opens it, and every caller shares that store.
    _ = try directory.open(.app)
    let stores = try await withThrowingTaskGroup(of: ReviewStore.self) { group in
      for _ in 0..<8 {
        group.addTask {
          let store = try await client.store()
          directory.track(store.database)
          return store
        }
      }
      return try await group.reduce(into: [ReviewStore]()) { $0.append($1) }
    }
    #expect(Set(stores.map { ObjectIdentifier($0.database as AnyObject) }).count == 1)
    #expect(await client.openStore != nil)

    await #expect(throws: StoreError.self) { try await ReviewStoreConnection.unavailable("none").store() }
  }

  @Test func signalNamesDependOnTheDatabase() {
    #expect(ChangeSignal(databasePath: "/a/diffraction.sqlite") != ChangeSignal(databasePath: "/b/diffraction.sqlite"))
    #expect(ChangeSignal(databasePath: "/a/diffraction.sqlite").name.hasPrefix("dev.diffraction.review-store.changed."))
  }
}

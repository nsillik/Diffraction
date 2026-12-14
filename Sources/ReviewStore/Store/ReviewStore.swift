import Dependencies
import Foundation
import Git
import SQLiteData

/// The review database and the object folders beside it, shared by the app, the CLI, and `diffraction mcp`.
///
/// Every read and write goes through this type, which applies the cross-process rules in docs/tech-stack.md,
/// "Cross-process changes":
///
/// - The database uses write-ahead logging and a five-second busy timeout, so two writers wait for each other
///   instead of failing.
/// - Writes are immediate transactions. GRDB 7 begins every write on a writable connection with
///   `BEGIN IMMEDIATE`, so a read never has to upgrade to a write lock.
/// - Only the app migrates. Every process checks the schema version inside each transaction, and refuses one
///   it does not know.
/// - Each write is one transaction, then ``ChangeSignal`` tells the other processes.
public struct ReviewStore: Sendable {
  /// Whether this process may migrate the database.
  public enum Role: Sendable {
    /// The app: creates the database and runs migrations.
    case app
    /// The CLI and the MCP server: use the database only as the app left it.
    case client
  }

  public let location: StoreLocation
  /// The connection, for observing queries (`@FetchAll` and friends). Write through the store's methods,
  /// never through this, so the schema is checked and other processes hear about the change.
  public let database: any DatabaseWriter
  public let objects: ObjectStore
  public let signal: ChangeSignal

  /// Opens the store. The app creates and migrates it. Any other process needs it to exist already, at the
  /// schema version this build knows.
  public static func open(at location: StoreLocation = .standard, role: Role) throws(StoreError) -> ReviewStore {
    let path = location.databaseURL.path
    switch role {
    case .app:
      try location.prepareDirectory()
    case .client:
      guard FileManager.default.fileExists(atPath: path) else { throw .noDatabase(path) }
    }

    let pool: DatabasePool
    do {
      var configuration = Configuration()
      configuration.busyMode = .timeout(5)
      configuration.foreignKeysEnabled = true
      configuration.label = "ReviewStore"
      pool = try DatabasePool(path: path, configuration: configuration)
    } catch {
      throw .unavailable(path, String(describing: error))
    }

    do {
      let found = try pool.read { try Schema.userVersion($0) }
      if found > Schema.version { throw StoreError.schemaTooNew(found: found, known: Schema.version) }
      switch role {
      case .app:
        if found < Schema.version { try Schema.migrator().migrate(pool) }
      case .client:
        if found < Schema.version { throw StoreError.schemaTooOld(found: found, known: Schema.version) }
      }
    } catch let error as StoreError {
      throw error
    } catch {
      throw .unavailable(path, String(describing: error))
    }

    return ReviewStore(
      location: location, database: pool, objects: ObjectStore(root: location.objectsURL),
      signal: ChangeSignal(databasePath: path))
  }

  init(location: StoreLocation, database: any DatabaseWriter, objects: ObjectStore, signal: ChangeSignal) {
    self.location = location
    self.database = database
    self.objects = objects
    self.signal = signal
  }

  /// Reads in one transaction, after checking the schema.
  @concurrent public func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    try await database.read { db in
      try Schema.check(db)
      return try body(db)
    }
  }

  /// Writes in one immediate transaction, after checking the schema, then signals other processes.
  @concurrent public func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    let result = try await database.write { db in
      try Schema.check(db)
      return try body(db)
    }
    signal.post()
    return result
  }

  /// Makes this process's observed queries fetch again, after another process wrote.
  @concurrent public func refreshObservers() async throws {
    try await database.write { db in
      try db.notifyChanges(in: .fullDatabase)
    }
  }

  /// Refreshes observed queries whenever another process signals a write, until the returned task is
  /// cancelled. It is listening for the signal by the time this returns.
  ///
  /// The app runs this for as long as it has the store open. It also hears its own writes, which costs one
  /// extra fetch of each observed query.
  public func startRefreshingObservers() -> Task<Void, Never> {
    let changes = signal.changes()
    return Task {
      for await _ in changes {
        do {
          try await refreshObservers()
        } catch is CancellationError where Task.isCancelled {
          // Shutdown can cancel an in-flight refresh after the last write.
          return
        } catch {
          reportIssue(error)
        }
      }
    }
  }
}

extension Schema {
  static func userVersion(_ db: Database) throws -> Int {
    try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
  }

  /// Fails unless the database is at exactly the version this build knows.
  static func check(_ db: Database) throws {
    let found = try userVersion(db)
    if found > version { throw StoreError.schemaTooNew(found: found, known: version) }
    if found < version { throw StoreError.schemaTooOld(found: found, known: version) }
  }
}

/// Where the database and the review object folders live.
public struct StoreLocation: Sendable, Hashable {
  /// The folder holding `diffraction.sqlite` and `objects/`.
  public var directory: URL

  /// The folder is resolved to its real path, symlinks included, so every process that names the same store
  /// derives the same change signal from it.
  public init(directory: URL) {
    self.directory = StoreLocation.canonical(directory)
  }

  /// The real path of a folder that may not exist yet: its deepest existing ancestor resolved with `realpath`,
  /// then the rest of the path.
  static func canonical(_ url: URL) -> URL {
    var existing = url.standardizedFileURL
    var rest: [String] = []
    while true {
      if let resolved = realpath(existing.path, nil) {
        defer { free(resolved) }
        var result = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        for component in rest.reversed() { result.appendPathComponent(component, isDirectory: true) }
        return result
      }
      let parent = existing.deletingLastPathComponent()
      guard parent.path != existing.path else { return url.standardizedFileURL }
      rest.append(existing.lastPathComponent)
      existing = parent
    }
  }

  /// `~/Library/Application Support/Diffraction`, or the folder in `DIFFRACTION_STORE` if it is set.
  ///
  /// The variable lets development and tests use a throwaway store with a real app, CLI, or MCP server. It
  /// moves only the review store, not the CLI's handoff tokens.
  public static var standard: StoreLocation {
    if let override = ProcessInfo.processInfo.environment["DIFFRACTION_STORE"], !override.isEmpty {
      return StoreLocation(directory: URL(fileURLWithPath: override, isDirectory: true))
    }
    return StoreLocation(directory: SupportDirectory.url)
  }

  public var databaseURL: URL { directory.appendingPathComponent("diffraction.sqlite") }
  public var objectsURL: URL { directory.appendingPathComponent("objects", isDirectory: true) }

  /// Creates the folder with owner-only permissions if it is missing.
  func prepareDirectory() throws(StoreError) {
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      throw .unavailable(directory.path, error.localizedDescription)
    }
  }
}

public enum StoreError: Error, Equatable, Sendable, LocalizedError {
  /// The database does not exist yet. Only the app creates it.
  case noDatabase(String)
  case unavailable(String, String)
  /// A newer Diffraction migrated the database.
  case schemaTooNew(found: Int, known: Int)
  /// The app has not yet migrated the database to this build's schema.
  case schemaTooOld(found: Int, known: Int)
  case reviewNotFound(ReviewID)
  case commentNotFound(CommentID)
  /// The actor may not make this change, such as an agent resolving a thread.
  case notAllowed(String)
  /// Content to keep for a comment does not hash to the id the diff showed.
  case contentMismatch(path: String)
  /// A comment's anchor does not fit its file, such as lines past the end.
  case invalidAnchor(String)
  case emptyBody
  /// A comment or reply is longer than ``ReviewStore/maximumBodyBytes``.
  case bodyTooLong(limit: Int)
  case objects(ObjectStoreError)

  public var errorDescription: String? {
    switch self {
    case let .noDatabase(path):
      "There is no Diffraction database at \(path) yet. Open Diffraction once to create it."
    case let .unavailable(path, message): "Could not open the Diffraction database at \(path): \(message)"
    case let .schemaTooNew(found, known):
      "A newer Diffraction updated its database (schema \(found); this program knows \(known)). "
        + "Restart the agent session to restart `diffraction mcp`, or update Diffraction."
    case let .schemaTooOld(found, known):
      "Diffraction's database is older than this program (schema \(found); this program needs \(known)). "
        + "Open Diffraction once to update it, then try again."
    case let .reviewNotFound(id): "No review \(id)."
    case let .commentNotFound(id): "No comment \(id)."
    case let .notAllowed(message): message
    case let .contentMismatch(path): "The content of \(path) does not match the diff it was shown in."
    case let .invalidAnchor(message): message
    case .emptyBody: "A comment or reply needs some text."
    case let .bodyTooLong(limit): "A comment or reply can be at most \(limit / 1024) KB."
    case let .objects(error): error.errorDescription
    }
  }
}

/// Opens the review store once, off the caller's actor, and hands it to everyone who asks.
///
/// Opening can wait for the busy timeout, such as when the app migrates while another process holds the
/// write lock, so it never runs on the main thread. A failed open is not kept: the next request tries again,
/// so the store becomes available once the lock is released.
public actor ReviewStoreConnection {
  private enum Source {
    case location(StoreLocation, ReviewStore.Role)
    case unavailable(String)
  }

  private let source: Source
  private var opened: ReviewStore?
  private var opening: Task<Result<ReviewStore, StoreError>, Never>?

  public init(location: StoreLocation, role: ReviewStore.Role) {
    source = .location(location, role)
  }

  /// A connection to a store that is already open.
  public init(store: ReviewStore) {
    source = .location(store.location, .client)
    opened = store
  }

  private init(unavailable reason: String) {
    source = .unavailable(reason)
  }

  /// A connection that never opens, for tests that do not use the store.
  public static func unavailable(_ reason: String) -> ReviewStoreConnection {
    ReviewStoreConnection(unavailable: reason)
  }

  /// The open store, opening it first if needed. Concurrent callers share one attempt.
  public func store() async throws(StoreError) -> ReviewStore {
    if let opened { return opened }
    guard case let .location(location, role) = source else {
      if case let .unavailable(reason) = source { throw .unavailable("(none)", reason) }
      throw .unavailable("(none)", "No review store.")
    }
    let attempt =
      opening
      ?? Task {
        await withCheckedContinuation { continuation in
          // Opening blocks for up to the busy timeout, so it runs on its own thread, not the cooperative pool.
          DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(
              returning: Result { () throws(StoreError) in try ReviewStore.open(at: location, role: role) })
          }
        }
      }
    opening = attempt
    let result = await attempt.value
    opening = nil
    let store = try result.get()
    opened = store
    return store
  }

  /// The store if it is open already, without trying to open it.
  public var openStore: ReviewStore? { opened }
}

extension DependencyValues {
  /// The review store. The app opens it in the background at launch, and each use waits for it or reports
  /// why it could not be opened, so the diff viewer keeps working without it.
  public var reviewStore: ReviewStoreConnection {
    get { self[ReviewStoreKey.self] }
    set { self[ReviewStoreKey.self] = newValue }
  }
}

private enum ReviewStoreKey: DependencyKey {
  static let liveValue = ReviewStoreConnection(location: .standard, role: .client)
  static let testValue = ReviewStoreConnection.unavailable("Tests must open their own review store.")
}

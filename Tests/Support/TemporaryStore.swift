import Foundation
import GRDB
import ReviewStore
import Synchronization
import Testing

/// The directory owns every connection, including ones still retained by models or dependencies.
nonisolated final class StoreTestDirectory: Sendable {
  let root: URL
  let location: StoreLocation
  private let databases = Mutex<[any DatabaseWriter]>([])

  init(_ prefix: String = "ReviewStoreTests") {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    root = StoreLocation(directory: folder).directory
    location = StoreLocation(directory: root.appendingPathComponent("store", isDirectory: true))
  }

  func open(_ role: ReviewStore.Role) throws -> ReviewStore {
    let store = try ReviewStore.open(at: location, role: role)
    track(store.database)
    return store
  }

  func track(_ database: any DatabaseWriter) {
    databases.withLock { writers in
      if !writers.contains(where: { $0 as AnyObject === database as AnyObject }) {
        writers.append(database)
      }
    }
  }

  /// Migration tests also close the old schema's pool before reopening as the app.
  func closeDatabases() -> Bool {
    let writers = databases.withLock { writers in
      defer { writers.removeAll() }
      return writers
    }
    var closed = true
    for writer in writers.reversed() {
      do {
        try writer.close()
      } catch {
        closed = false
        track(writer)
        Issue.record(error, "Closing a database in \(root.path)")
      }
    }
    return closed
  }

  deinit {
    guard closeDatabases() else { return }
    do {
      try FileManager.default.removeItem(at: root)
    } catch CocoaError.fileNoSuchFile {
      // Opening the store may have failed before it created the directory.
    } catch {
      Issue.record(error, "Removing \(root.path)")
    }
  }
}

/// A store opened as the app opens it, with optional clients on the same database.
nonisolated final class TemporaryStore: Sendable {
  let directory: StoreTestDirectory
  let store: ReviewStore
  var location: StoreLocation { directory.location }

  init(_ prefix: String = "ReviewStoreTests") throws {
    directory = StoreTestDirectory(prefix)
    store = try directory.open(.app)
  }

  func client() throws -> ReviewStore {
    try directory.open(.client)
  }

  /// A refresh already in progress can still be using the pool after cancellation.
  func withRefreshingObservers(
    isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> Void
  ) async throws {
    let task = store.startRefreshingObservers()
    do {
      try await operation()
    } catch {
      task.cancel()
      await task.value
      throw error
    }
    task.cancel()
    await task.value
  }
}

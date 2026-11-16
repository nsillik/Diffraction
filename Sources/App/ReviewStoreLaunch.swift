import AppKit
import Dependencies
import OSLog
import ReviewStore
import SQLiteData

nonisolated private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "review-store")

extension DependencyValues {
  /// Opens the review store as the app, which creates and migrates it, and makes it the database that
  /// observed queries read. A failure is logged and kept, so the diff viewer still works without comments.
  mutating func bootstrapDatabase() {
    do {
      let store = try ReviewStore.open(at: .standard, role: .app)
      reviewStore = .success(store)
      defaultDatabase = store.database
      logger.info("Opened the review store at \(store.location.databaseURL.path, privacy: .public)")
    } catch {
      reviewStore = .failure(error)
      logger.error("Could not open the review store: \(error.localizedDescription, privacy: .public)")
    }
  }
}

/// Keeps the app's observed queries current when another process writes, such as `diffraction mcp` saving an
/// agent's reply (see docs/tech-stack.md, "Cross-process changes").
@MainActor
final class ReviewStoreWatcher {
  private var signalTask: Task<Void, Never>?
  private var activation: NSObjectProtocol?

  func start() {
    @Dependency(\.reviewStore) var reviewStore
    guard case let .success(store) = reviewStore, signalTask == nil else { return }
    signalTask = store.startRefreshingObservers()
    // A safety net for a signal that was missed: look again whenever the app becomes active.
    activation = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      Task {
        do {
          try await store.refreshObservers()
        } catch {
          logger.error("Could not refresh the review store: \(error.localizedDescription, privacy: .public)")
        }
      }
    }
  }
}

import AppKit
import Dependencies
import OSLog
import ReviewStore

nonisolated private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "review-store")

extension DependencyValues {
  /// Makes the review store the app's: opened in the background by ``ReviewStoreWatcher``, which creates and
  /// migrates it. Until it opens, or if it cannot, the diff viewer works without comments.
  mutating func bootstrapDatabase() {
    reviewStore = ReviewStoreConnection(location: .standard, role: .app)
  }
}

/// Opens the review store at launch, and keeps the app's observed queries current when another process
/// writes, such as `diffraction mcp` saving an agent's reply (see docs/tech-stack.md, "Cross-process changes").
///
/// If the store cannot be opened, such as while another process holds the write lock during a migration, it
/// tries again whenever the app becomes active.
@MainActor
final class ReviewStoreWatcher {
  private var signalTask: Task<Void, Never>?
  private var openTask: Task<Void, Never>?
  private var activation: NSObjectProtocol?

  func start() {
    guard activation == nil else { return }
    activation = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.becameActive() }
    }
    open()
  }

  private func becameActive() {
    @Dependency(\.reviewStore) var connection
    guard signalTask != nil else {
      open()
      return
    }
    // A safety net for a signal that was missed: look again whenever the app becomes active.
    Task {
      guard let store = await connection.openStore else { return }
      do {
        try await store.refreshObservers()
      } catch {
        logger.error("Could not refresh the review store: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func open() {
    guard openTask == nil, signalTask == nil else { return }
    @Dependency(\.reviewStore) var connection
    openTask = Task {
      defer { openTask = nil }
      do {
        let store = try await connection.store()
        logger.info("Opened the review store at \(store.location.databaseURL.path, privacy: .public)")
        signalTask = store.startRefreshingObservers()
      } catch {
        logger.error("Could not open the review store: \(error.localizedDescription, privacy: .public)")
      }
    }
  }
}

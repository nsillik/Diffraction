import Foundation
import Synchronization

/// What the windows are doing that can take long, such as comparing, re-anchoring, or wrapping, so the
/// main-thread watchdog can name it when the main thread stops answering (issue #62).
///
/// Work marks itself with ``begin(_:)`` and ``end(_:)``. The watchdog reads ``current`` from its own thread
/// while the main thread is blocked, so the list is behind a lock, and marking costs a lock and a dictionary
/// write.
nonisolated public final class ActivityLog: Sendable {
  /// The app's log, which every window writes to.
  public static let shared = ActivityLog()

  private struct State {
    var next = 0
    var entries: [Int: Entry] = [:]
  }

  private struct Entry {
    var name: String
    var started: ContinuousClock.Instant
  }

  private let state = Mutex(State())

  public init() {}

  /// Marks the start of some work, and returns the token that ends it.
  public func begin(_ name: String) -> Int {
    let now = ContinuousClock.now
    return state.withLock { state in
      state.next &+= 1
      state.entries[state.next] = Entry(name: name, started: now)
      return state.next
    }
  }

  public func end(_ token: Int) {
    state.withLock { _ = $0.entries.removeValue(forKey: token) }
  }

  /// Runs synchronous work marked with a name.
  public func during<R>(_ name: String, _ work: () throws -> R) rethrows -> R {
    let token = begin(name)
    defer { end(token) }
    return try work()
  }

  /// What is under way, oldest first, each with how long it has run, such as "re-anchoring 12 comments in
  /// Diffraction (3.2 s)".
  public var current: [String] {
    let now = ContinuousClock.now
    return state.withLock { state in
      state.entries.values.sorted { $0.started < $1.started }.map { entry in
        let seconds = Double((now - entry.started).components.attoseconds) / 1e18
          + Double((now - entry.started).components.seconds)
        return "\(entry.name) (\(seconds.formatted(.number.precision(.fractionLength(1)))) s)"
      }
    }
  }
}

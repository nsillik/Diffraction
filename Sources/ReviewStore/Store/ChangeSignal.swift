import CryptoKit
import Foundation
import notify

/// A system-wide signal that one process wrote the review database, so the others can look again.
///
/// SQLite observation sees only writes made by the observing process. Every write through ``ReviewStore``
/// posts this signal after it commits, and the app refreshes its observed queries when it arrives (see
/// docs/tech-stack.md, "Cross-process changes"). It uses Darwin notifications: posting is one cheap call that
/// needs no run loop, so a short-lived CLI call can post on its way out.
///
/// The name includes a hash of the database's path, so a test database or a development store never wakes an
/// app that uses another database.
public struct ChangeSignal: Sendable, Hashable {
  public let name: String

  public init(databasePath: String) {
    let digest = SHA256.hash(data: Data(databasePath.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    self.name = "dev.diffraction.review-store.changed.\(digest)"
  }

  /// Tells every observer that the database changed.
  public func post() {
    notify_post(name)
  }

  /// Yields once for each signal, coalescing signals that arrive while the consumer is busy.
  ///
  /// The stream stops observing when the task iterating it ends.
  public func changes() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    var token: Int32 = NOTIFY_TOKEN_INVALID
    let queue = DispatchQueue(label: "dev.diffraction.review-store.signal")
    let status = notify_register_dispatch(name, &token, queue) { _ in
      continuation.yield()
    }
    guard status == NOTIFY_STATUS_OK else {
      continuation.finish()
      return stream
    }
    let registered = token
    continuation.onTermination = { _ in notify_cancel(registered) }
    return stream
  }
}

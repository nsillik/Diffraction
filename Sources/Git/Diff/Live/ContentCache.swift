import Foundation
import Synchronization

/// File content by blob id, least recently used out, bounded by bytes.
///
/// Committed content never changes, so entries stay valid across refreshes. The document load fills it
/// with the base versions it reads, so the first content requests do not run git again.
public final class ContentCache: Sendable {
  private struct State {
    var entries: [ObjectID: (content: FileContent, tick: UInt64)] = [:]
    var bytes = 0
    var tick: UInt64 = 0
  }

  private let state = Mutex(State())
  public let byteLimit: Int

  public init(byteLimit: Int = 128 << 20) {
    self.byteLimit = byteLimit
  }

  public subscript(id: ObjectID) -> FileContent? {
    state.withLock { state in
      guard let entry = state.entries[id] else { return nil }
      state.tick += 1
      state.entries[id] = (entry.content, state.tick)
      return entry.content
    }
  }

  public func insert(_ content: FileContent) {
    state.withLock { state in
      state.tick += 1
      if let old = state.entries[content.id] { state.bytes -= old.content.bytes.count }
      state.entries[content.id] = (content, state.tick)
      state.bytes += content.bytes.count
      while state.bytes > byteLimit, state.entries.count > 1,
        let oldest = state.entries.min(by: { $0.value.tick < $1.value.tick })
      {
        state.bytes -= oldest.value.content.bytes.count
        state.entries[oldest.key] = nil
      }
    }
  }

  public var byteCount: Int { state.withLock { $0.bytes } }
}

/// The size limits from docs/base-features.md, "Comparisons".
public enum DiffLimits {
  /// A file over this size is shown with its size, without its content.
  public static let fileBytes = 10 << 20
  /// A wholly untracked directory with more files than this collapses into one entry.
  public static let untrackedDirectoryFiles = 1_000
  /// A wholly untracked directory larger than this collapses into one entry.
  public static let untrackedDirectoryBytes = 20 << 20
  /// The most untracked content one load reads. Files past it are shown as too large.
  public static let untrackedBytesPerLoad = 64 << 20
}

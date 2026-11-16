import Foundation
import Synchronization

/// File content by blob id, least recently used out, bounded by everything its entries hold: text and line
/// indexes.
///
/// Committed content never changes, so entries stay valid across refreshes. The document load fills it
/// with the base versions it reads, so the first content requests do not run git again. With a
/// ``ContentRetention``, working-tree versions leave as soon as no window holds them.
public final class ContentCache: Sendable {
  private struct State {
    var entries: [ObjectID: (content: FileContent, bytes: Int, tick: UInt64)] = [:]
    var bytes = 0
    var tick: UInt64 = 0
  }

  private let state = Mutex(State())
  public let byteLimit: Int
  private let retention: ContentRetention?
  private let observation = Mutex<UInt64?>(nil)

  public init(byteLimit: Int = 128 << 20, retention: ContentRetention? = nil) {
    self.byteLimit = byteLimit
    self.retention = retention
    guard let retention else { return }
    // Weak, so the registry never keeps a cache alive.
    let token = retention.observe { [weak self] ids in self?.remove(ids) }
    observation.withLock { $0 = token }
  }

  deinit {
    if let retention, let token = observation.withLock({ $0 }) { retention.stopObserving(token) }
  }

  public subscript(id: ObjectID) -> FileContent? {
    state.withLock { state in
      guard let entry = state.entries[id] else { return nil }
      state.tick += 1
      state.entries[id]?.tick = state.tick
      return entry.content
    }
  }

  /// Adds content. A working-tree version, one that is not in the object store, is marked with the cache's
  /// retention registry, so it leaves once no window holds it.
  public func insert(_ content: FileContent, workingTree: Bool = false) {
    if workingTree { retention?.markWorkingTree(content.id) }
    let size = content.memoryBytes
    state.withLock { state in
      state.tick += 1
      if let old = state.entries[content.id] { state.bytes -= old.bytes }
      state.entries[content.id] = (content, size, state.tick)
      state.bytes += size
      while state.bytes > byteLimit, state.entries.count > 1,
        let oldest = state.entries.min(by: { $0.value.tick < $1.value.tick })
      {
        state.bytes -= oldest.value.bytes
        state.entries[oldest.key] = nil
      }
    }
  }

  /// Drops these entries now.
  public func remove(_ ids: Set<ObjectID>) {
    state.withLock { state in
      for id in ids {
        guard let entry = state.entries.removeValue(forKey: id) else { continue }
        state.bytes -= entry.bytes
      }
    }
  }

  /// Bytes held, text and line indexes included.
  public var byteCount: Int { state.withLock { $0.bytes } }
  public var count: Int { state.withLock { $0.entries.count } }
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

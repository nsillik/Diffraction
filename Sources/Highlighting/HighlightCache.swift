import Git
import Synchronization

/// Finished highlights by key, least recently used out, bounded by the bytes their runs hold.
///
/// A key is a blob id plus a language, so equal keys always mean equal results. Committed versions never
/// change, so their results survive every refresh. With a ``ContentRetention``, the results for a
/// working-tree version leave as soon as no window holds it. Syntax trees are never cached.
final class HighlightCache: Sendable {
  private struct Entry {
    var result: HighlightResult
    var bytes: Int
    var lastUse: UInt64
  }

  private struct State {
    var entries: [HighlightKey: Entry] = [:]
    var bytes = 0
    var clock: UInt64 = 0
  }

  let byteLimit: Int
  private let state = Mutex(State())
  private let retention: ContentRetention?
  private let observation = Mutex<UInt64?>(nil)

  /// - Parameters:
  ///   - byteLimit: The most to keep: runs and line indexes. The default is 256 MB.
  ///   - retention: Releases results for superseded working-tree versions.
  init(byteLimit: Int = 256 << 20, retention: ContentRetention? = nil) {
    self.byteLimit = byteLimit
    self.retention = retention
    guard let retention else { return }
    let token = retention.observe { [weak self] ids in self?.remove(contentIDs: ids) }
    observation.withLock { $0 = token }
  }

  deinit {
    if let retention, let token = observation.withLock({ $0 }) { retention.stopObserving(token) }
  }

  /// Drops the results for these contents, in every language.
  func remove(contentIDs ids: Set<ObjectID>) {
    state.withLock { state in
      for key in state.entries.keys where ids.contains(key.content) {
        if let entry = state.entries.removeValue(forKey: key) { state.bytes -= entry.bytes }
      }
    }
  }

  func result(for key: HighlightKey) -> HighlightResult? {
    state.withLock { state in
      guard state.entries[key] != nil else { return nil }
      state.clock += 1
      state.entries[key]!.lastUse = state.clock
      return state.entries[key]!.result
    }
  }

  func store(_ result: HighlightResult) {
    let bytes = result.text.memoryBytes
    state.withLock { state in
      state.clock += 1
      if let old = state.entries[result.key] { state.bytes -= old.bytes }
      state.entries[result.key] = Entry(result: result, bytes: bytes, lastUse: state.clock)
      state.bytes += bytes
      guard state.bytes > byteLimit else { return }
      // Evict in one pass down to 90% of the limit, so a full cache does not sort on every store.
      let target = byteLimit / 10 * 9
      for (key, entry) in state.entries.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
        guard state.bytes > target else { break }
        state.entries[key] = nil
        state.bytes -= entry.bytes
      }
    }
  }

  var totalBytes: Int { state.withLock { $0.bytes } }
  var count: Int { state.withLock { $0.entries.count } }
}

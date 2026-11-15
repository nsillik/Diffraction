import Synchronization

/// Finished highlights by key, least recently used out, bounded by the bytes their runs hold.
///
/// A key is a blob id plus a language, so equal keys always mean equal results. Committed versions never
/// change, so their results survive every refresh. Syntax trees are never cached.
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

  /// - Parameter byteLimit: The most run storage to keep. The default is 256 MB.
  init(byteLimit: Int = 256 << 20) {
    self.byteLimit = byteLimit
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

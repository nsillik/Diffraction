import Synchronization

/// Which working-tree versions of files an open window still shows, so that superseded versions leave the
/// shared caches at once instead of waiting for least-recently-used pressure.
///
/// Committed blobs never change, so they stay under each cache's byte bound. A working-tree version, which
/// is a rebuilt new side or an untracked file, is superseded as soon as an agent writes the file again.
/// Each window holds the blobs of the document it shows: its refresher reports them on every
/// ``DocumentRefresher/next(after:)`` call, and releases them when the window closes. Several windows can
/// share a cache, so a version leaves only when no window holds it. Each registered cache then drops it.
public final class ContentRetention: Sendable {
  /// The registry the live clients share.
  public static let shared = ContentRetention()

  /// One window's claim on the blobs it shows.
  public struct Holder: Hashable, Sendable {
    let id: UInt64
  }

  /// Working-tree ids nobody holds yet are forgotten, all at once, past this many. Their content stays
  /// under plain LRU. Held ids never count against it, however many there are. A document load marks its
  /// rebuilt sides before the window holds them, so this must exceed the files in any realistic diff; at
  /// about 100 bytes an id, it bounds the registry near 10 MB.
  static let unheldLimit = 100_000

  private struct State {
    var held: [Holder: Set<ObjectID>] = [:]
    var holders: [ObjectID: Int] = [:]
    var workingTree: Set<ObjectID> = []
    /// The working-tree ids that no holder holds: a subset of `workingTree`, kept so marking stays O(1).
    var unheld: Set<ObjectID> = []
    var nextID: UInt64 = 0
    var observers: [UInt64: @Sendable (Set<ObjectID>) -> Void] = [:]
  }

  private let state = Mutex(State())

  public init() {}

  public func makeHolder() -> Holder {
    state.withLock { state in
      state.nextID += 1
      return Holder(id: state.nextID)
    }
  }

  /// Marks content as a working-tree version, which leaves the caches once no window holds it.
  ///
  /// O(1), amortized: the unheld ids are forgotten in one pass each time they pass the limit.
  public func markWorkingTree(_ id: ObjectID) {
    state.withLock { state in
      state.workingTree.insert(id)
      guard state.holders[id] == nil else { return }
      state.unheld.insert(id)
      if state.unheld.count > ContentRetention.unheldLimit {
        state.workingTree.subtract(state.unheld)
        state.unheld.removeAll(keepingCapacity: true)
      }
    }
  }

  /// Replaces what a holder shows. Working-tree versions that it no longer shows, and that no other holder
  /// shows, are released from every registered cache.
  public func hold(_ ids: Set<ObjectID>, by holder: Holder) {
    let (released, observers) = state.withLock { state -> (Set<ObjectID>, [@Sendable (Set<ObjectID>) -> Void]) in
      let previous = state.held[holder] ?? []
      state.held[holder] = ids.isEmpty ? nil : ids
      for id in ids.subtracting(previous) {
        state.holders[id, default: 0] += 1
        state.unheld.remove(id)
      }
      var released = Set<ObjectID>()
      for id in previous.subtracting(ids) {
        let count = (state.holders[id] ?? 1) - 1
        state.holders[id] = count > 0 ? count : nil
        if count <= 0, state.workingTree.remove(id) != nil { released.insert(id) }
      }
      return (released, Array(state.observers.values))
    }
    guard !released.isEmpty else { return }
    for drop in observers { drop(released) }
  }

  /// Releases everything a holder shows, as when its window closes.
  public func release(_ holder: Holder) {
    hold([], by: holder)
  }

  /// Registers a cache. `drop` is called with released ids, outside the registry's lock.
  public func observe(_ drop: @escaping @Sendable (Set<ObjectID>) -> Void) -> UInt64 {
    state.withLock { state in
      state.nextID += 1
      state.observers[state.nextID] = drop
      return state.nextID
    }
  }

  public func stopObserving(_ token: UInt64) {
    state.withLock { _ = $0.observers.removeValue(forKey: token) }
  }

  /// Whether an id is a working-tree version that has not been released. For tests.
  func isWorkingTree(_ id: ObjectID) -> Bool { state.withLock { $0.workingTree.contains(id) } }

  /// Working-tree ids that no holder holds. For tests.
  var unheldCount: Int { state.withLock { $0.unheld.count } }
}

extension DiffDocument {
  /// Every blob the document's files reference.
  public var blobs: Set<ObjectID> {
    Set(files.flatMap { [$0.old?.blob, $0.new?.blob] }.compactMap(\.self))
  }
}

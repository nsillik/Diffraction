import Darwin

/// Why a highlight stopped before it finished.
enum HighlightStop: Error, Equatable, Sendable {
  /// The task was cancelled.
  case cancelled
  /// The file used up its CPU-time limit.
  case timedOut
}

/// The CPU-time limit for one file, plus Swift task cancellation, checked from Tree-sitter's progress
/// callbacks while parsing and querying.
///
/// The limit counts the calling thread's CPU time, not wall time, so a busy machine does not time out an
/// honest file. A highlight runs synchronously on one thread from start to finish, so the thread's clock
/// covers exactly this file's work. Owned by one highlight on one thread, and never shared.
final class Budget {
  private let cpuDeadline: UInt64
  private(set) var stop: HighlightStop?

  /// - Parameter cpuLimit: The CPU time this file may use, or nil for no limit.
  init(cpuLimit: Duration?) {
    if let cpuLimit {
      cpuDeadline = Budget.threadCPUTime() &+ Budget.nanoseconds(cpuLimit)
    } else {
      cpuDeadline = .max
    }
  }

  /// Returns true when work should stop. Tree-sitter calls this often, so it stays cheap.
  func shouldStop() -> Bool {
    if stop != nil { return true }
    if Task.isCancelled {
      stop = .cancelled
    } else if cpuDeadline != .max, Budget.threadCPUTime() > cpuDeadline {
      stop = .timedOut
    }
    return stop != nil
  }

  /// Throws the reason work stopped, if it did.
  func check() throws(HighlightStop) {
    if let stop { throw stop }
  }

  /// The calling thread's CPU time in nanoseconds.
  static func threadCPUTime() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
  }

  static func nanoseconds(_ duration: Duration) -> UInt64 {
    let (seconds, attoseconds) = duration.components
    guard seconds >= 0 else { return 0 }
    return UInt64(seconds) &* 1_000_000_000 &+ UInt64(attoseconds / 1_000_000_000)
  }
}

extension Budget {
  /// A progress callback context for Tree-sitter's C API. The budget outlives every call that uses it.
  var unretained: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

  static func from(_ payload: UnsafeMutableRawPointer?) -> Budget {
    Unmanaged<Budget>.fromOpaque(payload!).takeUnretainedValue()
  }
}

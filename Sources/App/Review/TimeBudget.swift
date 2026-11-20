import Foundation

/// A deadline that work off the main actor can check, from any clock, such as the test clock.
nonisolated struct TimeBudget: Sendable {
  /// Whether the time is up.
  let isSpent: @Sendable () -> Bool

  init(_ duration: Duration, clock: any Clock<Duration>) {
    isSpent = Self.deadline(duration, clock)
  }

  init(isSpent: @escaping @Sendable () -> Bool) {
    self.isSpent = isSpent
  }

  private static func deadline<C: Clock<Duration>>(_ duration: Duration, _ clock: C) -> @Sendable () -> Bool {
    let deadline = clock.now.advanced(by: duration)
    return { clock.now >= deadline }
  }
}

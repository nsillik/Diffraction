import AppKit
import DiffViewer
import Foundation
import OSLog
import Synchronization

nonisolated private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "watchdog")

/// Notices when the main thread stops answering, and says what the windows were doing (issue #62).
///
/// A timer on the main thread cannot report a hang of the main thread, so a thread of its own sends the main
/// queue a small block every quarter of a second, and notes when each one runs. When none has run for
/// ``threshold``, it logs a fault naming what ``ActivityLog`` says is under way, such as comparing or
/// re-anchoring, and leaves a marker file. It removes the marker when the main thread answers again, so a
/// marker found at launch means the app was quit while it hung, and the app says so (``previousHang(at:)``).
nonisolated final class MainThreadWatchdog: Sendable {
  /// How long the main thread may go without answering before it counts as hung.
  static let threshold: Duration = .seconds(2)
  /// How often the main thread is asked to answer.
  static let interval: Duration = .milliseconds(250)

  /// What the watchdog notices, from when the main thread last answered.
  enum Event: Equatable {
    /// The main thread has not answered for this long.
    case stalled(Duration)
    /// The main thread answered again, after this long.
    case recovered(Duration)
  }

  /// Decides when the main thread counts as hung and when it has recovered, from instants alone, so it is
  /// tested without waiting.
  struct Detector {
    let threshold: Duration
    /// When the main thread last answered.
    private(set) var lastAnswer: SuspendingClock.Instant
    /// When the main thread last answered before the stall reported now, if one is.
    private(set) var stalledAfter: SuspendingClock.Instant?

    init(threshold: Duration = MainThreadWatchdog.threshold, start: SuspendingClock.Instant) {
      self.threshold = threshold
      lastAnswer = start
    }

    mutating func answered(at instant: SuspendingClock.Instant) {
      lastAnswer = max(lastAnswer, instant)
    }

    /// What has changed by `now`: a stall to report, the end of one, or nothing.
    mutating func check(at now: SuspendingClock.Instant) -> Event? {
      if let stalledAfter {
        guard lastAnswer > stalledAfter else { return nil }
        self.stalledAfter = nil
        return .recovered(lastAnswer - stalledAfter)
      }
      guard now - lastAnswer >= threshold else { return nil }
      stalledAfter = lastAnswer
      return .stalled(now - lastAnswer)
    }
  }

  /// What a marker file records: when the main thread stopped answering, and what was under way.
  struct Hang: Codable, Equatable {
    var date: Date
    var activities: [String]
  }

  private struct State {
    var detector: Detector
    var pingOutstanding = false
    var started = false
  }

  private let state: Mutex<State>
  private let marker: URL
  private let activities: ActivityLog

  /// `marker` is the file left while the main thread is hung.
  init(marker: URL, activities: ActivityLog = .shared) {
    self.marker = marker
    self.activities = activities
    // The suspending clock stops while the Mac sleeps, so waking up is not a hang.
    state = Mutex(State(detector: Detector(start: SuspendingClock.now)))
  }

  /// The marker's place in a store folder.
  static func marker(in directory: URL) -> URL {
    directory.appendingPathComponent("main-thread-hang.json")
  }

  /// Starts watching, once.
  func start() {
    let alreadyStarted = state.withLock { state in
      defer { state.started = true }
      return state.started
    }
    guard !alreadyStarted else { return }
    let thread = Thread { [self] in run() }
    thread.name = "Diffraction main-thread watchdog"
    thread.qualityOfService = .utility
    thread.start()
  }

  private func run() {
    let interval = Double(Self.interval.components.attoseconds) / 1e18 + Double(Self.interval.components.seconds)
    while true {
      Thread.sleep(forTimeInterval: interval)
      let now = SuspendingClock.now
      let (event, ping) = state.withLock { state in
        let event = state.detector.check(at: now)
        defer { state.pingOutstanding = true }
        return (event, !state.pingOutstanding)
      }
      if ping {
        DispatchQueue.main.async { [self] in
          let answered = SuspendingClock.now
          state.withLock { state in
            state.detector.answered(at: answered)
            state.pingOutstanding = false
          }
        }
      }
      if let event { report(event) }
    }
  }

  private func report(_ event: Event) {
    switch event {
    case let .stalled(duration):
      // A modal dialog holds up the main queue while it waits for a click, which is no hang.
      guard !activities.isWaitingForUser else {
        logger.info("The main thread waits on a dialog")
        return
      }
      let under = activities.current
      let doing = under.isEmpty ? "nothing named" : under.joined(separator: "; ")
      logger.fault(
        "The main thread has not answered for \(duration.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))), privacy: .public). Under way: \(doing, privacy: .public)")
      let hang = Hang(date: Date(), activities: under)
      do {
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(hang).write(to: marker, options: .atomic)
      } catch {
        logger.error("Could not write the hang marker: \(error.localizedDescription, privacy: .public)")
      }
    case let .recovered(duration):
      logger.error(
        "The main thread answered again after \(duration.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))), privacy: .public)")
      try? FileManager.default.removeItem(at: marker)
    }
  }

  /// The hang a marker records, which is then removed, so the app mentions it once. Nil if there is none.
  static func previousHang(at marker: URL) -> Hang? {
    guard let data = try? Data(contentsOf: marker) else { return nil }
    try? FileManager.default.removeItem(at: marker)
    return try? JSONDecoder().decode(Hang.self, from: data)
  }

  /// Tells the user that the last session hung, and how to read about it.
  @MainActor
  static func explain(_ hang: Hang) {
    let alert = NSAlert()
    alert.messageText = "Diffraction Stopped Responding Last Time"
    let doing = hang.activities.isEmpty ? "" : " It was \(hang.activities.joined(separator: "; "))."
    alert.informativeText = """
      On \(hang.date.formatted(date: .abbreviated, time: .standard)), the app stopped responding and was quit \
      before it recovered.\(doing) The system log has the details, under the subsystem dev.diffraction.Diffraction.
      """
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Copy Log Command")
    let response = ActivityLog.shared.during("showing the previous hang", waitsForUser: true) { alert.runModal() }
    if response == .alertSecondButtonReturn {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(logCommand(for: hang), forType: .string)
    }
  }

  /// A `log show` command for the minute before a hang and the time after it.
  static func logCommand(for hang: Hang) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let start = formatter.string(from: hang.date.addingTimeInterval(-60))
    return "/usr/bin/log show --info --start \"\(start)\" --predicate 'subsystem == \"dev.diffraction.Diffraction\"'"
  }
}

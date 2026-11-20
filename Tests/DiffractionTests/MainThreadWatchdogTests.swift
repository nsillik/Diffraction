import DiffViewer
import Foundation
import Testing

@testable import Diffraction

/// The watchdog's decisions, from instants alone, and its marker (issue #62).
struct MainThreadWatchdogTests {
  typealias Detector = MainThreadWatchdog.Detector
  let start = SuspendingClock.now

  @Test func aMainThreadThatAnswersNeverCountsAsHung() {
    var detector = Detector(threshold: .seconds(2), start: start)
    for tick in 1...40 {
      let now = start.advanced(by: .milliseconds(250 * tick))
      detector.answered(at: now)
      #expect(detector.check(at: now) == nil)
    }
  }

  @Test func aStallIsReportedOnceAndItsEndOnce() {
    var detector = Detector(threshold: .seconds(2), start: start)
    #expect(detector.check(at: start.advanced(by: .milliseconds(1_999))) == nil)
    #expect(detector.check(at: start.advanced(by: .seconds(2))) == .stalled(.seconds(2)))
    // Still hung: nothing new to say.
    #expect(detector.check(at: start.advanced(by: .seconds(5))) == nil)
    detector.answered(at: start.advanced(by: .seconds(7)))
    #expect(detector.check(at: start.advanced(by: .milliseconds(7_250))) == .recovered(.seconds(7)))
    #expect(detector.check(at: start.advanced(by: .milliseconds(7_500))) == nil)
    // A later stall is reported again.
    #expect(detector.check(at: start.advanced(by: .seconds(9))) == .stalled(.seconds(2)))
  }

  @Test func aMarkerIsReadOnceAtTheNextLaunch() throws {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("MainThreadWatchdogTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = MainThreadWatchdog.marker(in: folder)
    #expect(MainThreadWatchdog.previousHang(at: marker) == nil)

    let hang = MainThreadWatchdog.Hang(
      date: Date(timeIntervalSince1970: 1_800_000_000), activities: ["re-anchoring 3 comments in project (2.5 s)"])
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try JSONEncoder().encode(hang).write(to: marker)
    #expect(MainThreadWatchdog.previousHang(at: marker) == hang)
    #expect(MainThreadWatchdog.previousHang(at: marker) == nil)
    #expect(MainThreadWatchdog.logCommand(for: hang).contains("subsystem == \"dev.diffraction.Diffraction\""))
  }

  @Test func theActivityLogNamesWhatIsUnderWay() {
    let log = ActivityLog()
    let comparing = log.begin("comparing changes since round 9")
    let wrapping = log.begin("wrapping lines")
    #expect(log.current.map { $0.prefix { $0 != "(" } } == ["comparing changes since round 9 ", "wrapping lines "])
    log.end(comparing)
    #expect(log.current.count == 1)
    log.end(wrapping)
    #expect(log.current.isEmpty)
  }
}

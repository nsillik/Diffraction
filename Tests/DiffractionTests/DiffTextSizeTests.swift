import DiffViewer
import Foundation
import Testing

@testable import Diffraction

/// View › Bigger, Smaller, and Actual Size, against defaults of their own, so the user's are never touched.
@MainActor
@Suite struct DiffTextSizeTests {
  let defaults: UserDefaults
  let suite = "DiffTextSizeTests-\(UUID().uuidString)"

  init() {
    defaults = UserDefaults(suiteName: suite)!
  }

  @Test func stepsAreSavedAndStopAtTheLimits() {
    defer { defaults.removePersistentDomain(forName: suite) }
    let size = DiffTextSize(defaults: defaults)
    #expect(size.size == 12)

    size.bigger()
    #expect(defaults.double(forKey: DiffFont.sizeKey) == 13)
    size.smaller()
    size.smaller()
    #expect(defaults.double(forKey: DiffFont.sizeKey) == 11)
    size.actualSize()
    #expect(size.size == 12)

    for _ in 0..<20 { size.bigger() }
    #expect(size.size == 32)
    for _ in 0..<20 { size.smaller() }
    #expect(size.size == 9)
  }

  @Test func aStepStartsFromWhatSettingsSaved() {
    defer { defaults.removePersistentDomain(forName: suite) }
    let size = DiffTextSize(defaults: defaults)
    size.bigger()
    // Settings writes the defaults directly.
    defaults.set(20.0, forKey: DiffFont.sizeKey)

    size.smaller()

    #expect(defaults.double(forKey: DiffFont.sizeKey) == 18)
  }
}

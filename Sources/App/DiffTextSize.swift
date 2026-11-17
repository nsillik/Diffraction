import AppKit
import DiffViewer

/// View › Bigger, Smaller, and Actual Size: the diff's text size, kept in user defaults as Settings keeps it
/// (see docs/ux.md, "Text size").
///
/// Each step reads the stored size first, so it steps from the size now, even right after a change in
/// Settings. At a limit it beeps.
@MainActor
final class DiffTextSize {
  private let defaults: UserDefaults
  private var monitor: Any?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  /// Takes ⌘= as Bigger, as ⌘+ is, since ⌘+ needs Shift on most layouts.
  func start() {
    guard monitor == nil else { return }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
      guard modifiers == .command, event.charactersIgnoringModifiers == "=", let self else { return event }
      MainActor.assumeIsolated { self.bigger() }
      return nil
    }
  }

  /// The stored size, as the diff draws it.
  var size: CGFloat {
    let stored = defaults.double(forKey: DiffFont.sizeKey)
    return DiffFont(size: stored > 0 ? CGFloat(stored) : DiffFont.defaultSize).size
  }

  func bigger() { set(DiffFont.bigger(than: size)) }

  func smaller() { set(DiffFont.smaller(than: size)) }

  func actualSize() { set(size == DiffFont.defaultSize ? nil : DiffFont.defaultSize) }

  private func set(_ newSize: CGFloat?) {
    guard let newSize else {
      NSSound.beep()
      return
    }
    defaults.set(Double(newSize), forKey: DiffFont.sizeKey)
  }
}

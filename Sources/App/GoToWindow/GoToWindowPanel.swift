import AppKit
import SwiftUI

/// The floating panel of Window › Go to Window…: a search field over the open windows (see docs/ux.md,
/// "Go to Window"). It closes when it loses the keys.
final class GoToWindowPanel: NSPanel, NSWindowDelegate, NSSearchFieldDelegate {
  private let model: GoToWindowModel
  private let dismissed: () -> Void
  private var isDismissed = false
  private let field = NSSearchField()

  private static let width: CGFloat = 640
  private static let fieldHeight: CGFloat = 36
  private static let fieldMargin: CGFloat = 12
  private static let visibleRows: CGFloat = 8.5

  init(model: GoToWindowModel, dismissed: @escaping () -> Void) {
    self.model = model
    self.dismissed = dismissed
    // The size stays as the query changes, so the rows do not move under the pointer.
    let rows = min(max(CGFloat(model.rows.count), 2), Self.visibleRows)
    let listHeight = rows * GoToWindowList.rowHeight + 2 * GoToWindowList.padding
    let size = NSSize(width: Self.width, height: Self.fieldMargin + Self.fieldHeight + listHeight)
    super.init(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered,
      defer: false)
    title = "Go to Window"
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      standardWindowButton(button)?.isHidden = true
    }
    isFloatingPanel = true
    // Losing the keys closes it, so it must not come back when the app is active again.
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isRestorable = false
    isExcludedFromWindowsMenu = true
    tabbingMode = .disallowed
    animationBehavior = .utilityWindow
    // It opens in the Space the user is in, over a window in full screen too.
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    delegate = self

    field.placeholderString = "Go to Window"
    field.setAccessibilityLabel("Go to Window")
    field.controlSize = .large
    field.font = .systemFont(ofSize: 16)
    field.sendsSearchStringImmediately = true
    field.delegate = self

    let list = NSHostingView(
      rootView: GoToWindowList(model: model) { [weak self] in self?.announceSelection() })
    list.sizingOptions = []
    list.safeAreaRegions = []
    let background = NSVisualEffectView()
    background.material = .popover
    background.state = .active
    for view in [field, list] {
      view.translatesAutoresizingMaskIntoConstraints = false
      background.addSubview(view)
    }
    NSLayoutConstraint.activate([
      field.topAnchor.constraint(equalTo: background.topAnchor, constant: Self.fieldMargin),
      field.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: Self.fieldMargin),
      field.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -Self.fieldMargin),
      field.heightAnchor.constraint(equalToConstant: Self.fieldHeight),
      list.topAnchor.constraint(equalTo: field.bottomAnchor),
      list.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      list.bottomAnchor.constraint(equalTo: background.bottomAnchor),
    ])
    contentView = background
    setContentSize(size)
    initialFirstResponder = field
  }

  override var canBecomeKey: Bool { true }

  /// Shows the panel at the top centre of a window, or of the screen without one.
  func show(over window: NSWindow?) {
    let screen = window?.screen ?? NSScreen.main
    if let visible = screen?.visibleFrame {
      setFrameOrigin(Self.origin(of: frame.size, over: window?.frame ?? visible, in: visible))
    }
    makeKeyAndOrderFront(nil)
    makeFirstResponder(field)
    announceSelection()
  }

  /// The panel's origin, a little below the top of the area, and inside the screen.
  static func origin(of size: NSSize, over area: NSRect, in visible: NSRect) -> NSPoint {
    let x = area.midX - size.width / 2
    let y = area.maxY - 80 - size.height
    return NSPoint(
      x: max(visible.minX, min(x, visible.maxX - size.width)), y: max(visible.minY, min(y, visible.maxY - size.height)))
  }

  func dismiss() {
    guard !isDismissed else { return }
    isDismissed = true
    orderOut(nil)
    dismissed()
    // Its owner let go of it, perhaps inside one of AppKit's calls on it, which still needs it.
    DispatchQueue.main.async { withExtendedLifetime(self) {} }
  }

  func windowDidResignKey(_ notification: Notification) {
    dismiss()
  }

  /// Escape, wherever the keys are.
  override func cancelOperation(_ sender: Any?) {
    dismiss()
  }

  // MARK: The search field

  func controlTextDidChange(_ notification: Notification) {
    model.query = field.stringValue
  }

  /// ⌃N and ⌃P arrive as the arrow keys' commands.
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(moveDown(_:)): model.moveSelection(by: 1)
    case #selector(moveUp(_:)): model.moveSelection(by: -1)
    case #selector(insertNewline(_:)): model.returnPressed()
    case #selector(cancelOperation(_:)): dismiss()
    default: return false
    }
    return true
  }

  /// The keys stay in the field, so VoiceOver is told which row is selected.
  private func announceSelection() {
    let selectedID = model.selectedID
    let selected = model.rows.first { $0.id == selectedID }
    NSAccessibility.post(
      element: self, notification: .announcementRequested,
      userInfo: [
        .announcement: selected?.entry.accessibilityLabel ?? "No matching windows",
        .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
  }
}

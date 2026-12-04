import AppKit
import Testing

@testable import ReviewUI

/// Which field takes the keys when a thread has more than one copy, such as one open in the inspector and one
/// hidden in the diff (issue #77).
@MainActor
@Suite struct CommentFocusTests {
  /// Runs what the field queued for the main queue's next turn.
  private func nextTurn() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  @Test(arguments: [false, true])
  func aHiddenFieldNeverTakesTheKeys(hidden: Bool) async {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    window.contentView = root
    let thread = NSView(frame: root.bounds)
    thread.isHidden = hidden
    let field = CommentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.wantsFocusWhenShown = true
    thread.addSubview(field)

    // When it joins the window.
    root.addSubview(thread)
    await nextTurn()
    #expect((window.firstResponder === field) == !hidden)

    // When it is asked to.
    window.makeFirstResponder(nil)
    field.takeFocus()
    await nextTurn()
    #expect((window.firstResponder === field) == !hidden)
  }
}

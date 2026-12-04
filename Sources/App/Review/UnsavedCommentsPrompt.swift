import AppKit
import DiffViewer

/// The warning before a send or an approval that would leave typed comments out (issue #61), or before closing a
/// window that would lose them (issue #76).
///
/// It says how many comments are not saved and where, and offers Cancel, the default, so Return never sends,
/// and Send Anyway or Approve Anyway. Going ahead keeps their text where it is; Cancel takes the reader to
/// the first of them.
struct UnsavedCommentsPrompt {
  /// What the reader asked for.
  enum Action: Equatable {
    case send
    case sendAgain
    case approve
    case markReviewed
    case close
  }

  let action: Action
  let comments: [WindowReviewModel.UnsavedComment]

  var title: String {
    comments.count == 1 ? "1 Comment Isn't Saved" : "\(comments.count) Comments Aren't Saved"
  }

  /// The button that goes ahead.
  var proceedTitle: String {
    switch action {
    case .send, .sendAgain: "Send Anyway"
    case .approve: "Approve Anyway"
    case .markReviewed: "Mark Anyway"
    case .close: "Close Anyway"
    }
  }

  /// One comment a line, since a place such as "Foo.swift, line 12" has commas of its own, then what going
  /// ahead does.
  var message: String {
    let list = comments.map { "\u{2022} \($0.description.prefix(1).uppercased())\($0.description.dropFirst())" }
    if action == .close {
      return list.joined(separator: "\n") + "\n\nClosing the window discards \(comments.count == 1 ? "its" : "their") text."
    }
    let doing =
      switch action {
      case .send, .sendAgain: "Sending"
      case .approve: "Approving"
      case .markReviewed: "Marking the code reviewed"
      case .close: "Closing the window"
      }
    let leaves = comments.count == 1 ? "leaves it out, and keeps its text" : "leaves them out, and keeps their text"
    var after = ["\(doing) \(leaves) where it is."]
    if comments.contains(where: { $0.kind == .keptFromEscape }) {
      after.append("A closed comment's text was kept when it was closed with Escape, and comes back when you start that comment again.")
    }
    return list.joined(separator: "\n") + "\n\n" + after.joined(separator: " ")
  }

  /// The alert, with Cancel as the default button, for Return. ``ask(on:)`` gives it Escape too.
  func makeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    let proceed = alert.addButton(withTitle: proceedTitle)
    let cancel = alert.addButton(withTitle: "Cancel")
    // Return cancels, so a stray key press never sends without the comments.
    proceed.keyEquivalent = ""
    cancel.keyEquivalent = "\r"
    return alert
  }

  /// Whether the alert's answer goes ahead.
  static func proceeds(_ response: NSApplication.ModalResponse) -> Bool {
    response == .alertFirstButtonReturn
  }

  /// Whether a key press is Escape in the alert. NSAlert gives Escape only to a Cancel button that does not
  /// also hold Return, so the alert answers it itself.
  static func isEscape(_ event: NSEvent, in alertWindow: NSWindow) -> Bool {
    event.type == .keyDown && event.keyCode == 53 && event.window === alertWindow
  }

  /// Asks in a sheet on the window, or in a dialog of its own if there is no window.
  @MainActor
  func ask(on window: NSWindow?) async -> Bool {
    let alert = makeAlert()
    let cancel = alert.buttons[1]
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak alert, weak cancel] event in
      // Events arrive on the main thread.
      let cancelled = MainActor.assumeIsolated { () -> Bool in
        guard let alert, let cancel, Self.isEscape(event, in: alert.window) else { return false }
        cancel.performClick(nil)
        return true
      }
      return cancelled ? nil : event
    }
    defer { monitor.map(NSEvent.removeMonitor) }
    if let window, window.isVisible {
      return Self.proceeds(await alert.beginSheetModal(for: window))
    }
    NSApp.activate()
    let response = ActivityLog.shared.during("asking about unsaved comments", waitsForUser: true) { alert.runModal() }
    return Self.proceeds(response)
  }
}

import AppKit
import SwiftUI

/// The toolbar's search field (see docs/ux.md, "Search").
///
/// It is a toolbar item of the window's own rather than `.searchable`, because the system always puts its
/// search item last among the trailing items: over the inspector while it shows, apart from the diff it
/// searches (issue #34). Typing searches, Return goes to the next match and gives the keys back to the diff,
/// and Escape or the clear button ends the search.
struct DiffSearchField: NSViewRepresentable {
  let model: ComparisonWindowModel

  func makeNSView(context: Context) -> FocusingSearchField {
    let field = FocusingSearchField()
    // A field made because the keys were asked for, as the find bar's is in a narrow window, takes them once
    // it is in a window.
    context.coordinator.handledRequests = model.isSearchFieldFocused ? -1 : model.searchFocusRequests
    field.joinedWindow = { [weak coordinator = context.coordinator] field in coordinator?.focusIfAsked(field) }
    field.placeholderString = "Search Diff"
    field.setAccessibilityLabel("Search Diff")
    field.sendsSearchStringImmediately = true
    field.delegate = context.coordinator
    field.target = context.coordinator
    field.action = #selector(Coordinator.textChanged(_:))
    return field
  }

  func updateNSView(_ field: FocusingSearchField, context: Context) {
    context.coordinator.model = model
    if field.stringValue != model.searchText { field.stringValue = model.searchText }
    // ⌘F and `/` ask for the keys. Reading the count here makes each request update the field.
    _ = model.searchFocusRequests
    context.coordinator.focusIfAsked(field)
  }

  func makeCoordinator() -> Coordinator { Coordinator(model: model) }

  final class Coordinator: NSObject, NSSearchFieldDelegate {
    var model: ComparisonWindowModel
    /// The last request for the keys this field answered.
    var handledRequests = 0
    private var isFocusing = false

    init(model: ComparisonWindowModel) {
      self.model = model
    }

    /// Takes the keys if they were asked for since last time. The field may not be in a window yet, as when
    /// it was just made; it tries again when it joins one, one turn of the main queue later, after SwiftUI's
    /// pass. If it cannot take them, the window no longer thinks it has them.
    func focusIfAsked(_ field: FocusingSearchField) {
      guard handledRequests != model.searchFocusRequests, field.window != nil, !isFocusing else { return }
      isFocusing = true
      DispatchQueue.main.async { [weak self, weak field] in
        guard let self else { return }
        self.isFocusing = false
        guard let field, let window = field.window else { return }
        self.handledRequests = self.model.searchFocusRequests
        if field.currentEditor() == nil, !window.makeFirstResponder(field) {
          self.model.isSearchFieldFocused = false
        }
      }
    }

    @objc func textChanged(_ field: NSSearchField) {
      if model.searchText != field.stringValue { model.searchText = field.stringValue }
    }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSSearchField else { return }
      textChanged(field)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
      model.isSearchFieldFocused = true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
      model.isSearchFieldFocused = false
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      switch selector {
      case #selector(NSResponder.insertNewline(_:)):
        model.searchSubmitted()
        return true
      case #selector(NSResponder.cancelOperation(_:)):
        model.searchDone()
        return true
      default:
        return false
      }
    }
  }
}

/// A search field that says when it joins a window, so a request for the keys made before then is answered.
final class FocusingSearchField: NSSearchField {
  var joinedWindow: ((FocusingSearchField) -> Void)?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { joinedWindow?(self) }
  }
}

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

  func makeNSView(context: Context) -> NSSearchField {
    let field = NSSearchField()
    field.placeholderString = "Search Diff"
    field.setAccessibilityLabel("Search Diff")
    field.sendsSearchStringImmediately = true
    field.delegate = context.coordinator
    field.target = context.coordinator
    field.action = #selector(Coordinator.textChanged(_:))
    return field
  }

  func updateNSView(_ field: NSSearchField, context: Context) {
    context.coordinator.model = model
    if field.stringValue != model.searchText { field.stringValue = model.searchText }
    // ⌘F and `/` ask for the keys.
    if model.isSearchFieldFocused, let window = field.window, field.currentEditor() == nil {
      window.makeFirstResponder(field)
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(model: model) }

  final class Coordinator: NSObject, NSSearchFieldDelegate {
    var model: ComparisonWindowModel

    init(model: ComparisonWindowModel) {
      self.model = model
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

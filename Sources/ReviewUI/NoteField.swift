import AppKit
import SwiftUI

/// The field at the bottom of the inspector, "Note to agent…", which adds review comments (issue #76).
///
/// It is always there, so a note takes one shortcut and the diff stays where it is. ⌘Return saves the text as a
/// draft review comment and clears the field, which keeps the keys for the next one. Escape gives them back to the
/// diff and keeps the text.
struct NoteField: View {
  @Bindable var model: ComposerModel
  /// Why the review takes no comments now, or nil if it does.
  let restriction: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      NoteTextEditor(model: model, text: $model.text, focusRequest: model.focusRequest, restriction: restriction)
        // Under a scroll bar too, where the text view does not reach.
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color(nsColor: .separatorColor)))
      if let restriction {
        Text(restriction)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else if model.hasUnsavedText {
        Text("\u{2318}\u{21A9} to add, Esc to go back to the diff")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if let error = model.errorMessage {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
  }
}

/// The note's text: one line tall at first, growing to ``maximumLines`` and then scrolling.
struct NoteTextEditor: NSViewRepresentable {
  static let maximumLines = 6

  let model: ComposerModel
  @Binding var text: String
  let focusRequest: Int
  let restriction: String?
  @Environment(\.commentTextScale) private var scale

  func makeNSView(context: Context) -> NSScrollView {
    let view = CommentTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
    view.prompt = "Note to agent\u{2026}"
    view.delegate = context.coordinator
    view.isVerticallyResizable = true
    view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    view.autoresizingMask = [.width]
    // The field's edge stays put while its text scrolls, so SwiftUI draws it.
    view.layer?.borderWidth = 0
    view.layer?.cornerRadius = 0
    view.setAccessibilityLabel("Note to agent")
    let scrollView = NSScrollView(frame: view.frame)
    scrollView.drawsBackground = false
    scrollView.borderType = .noBorder
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.verticalScrollElasticity = .none
    scrollView.documentView = view
    return scrollView
  }

  func updateNSView(_ scrollView: NSScrollView, context: Context) {
    context.coordinator.parent = self
    guard let view = scrollView.documentView as? CommentTextView else { return }
    let fontSize = (CommentTextView.standardFontSize * scale).rounded()
    if view.fontSize != fontSize {
      view.fontSize = fontSize
      scrollView.invalidateIntrinsicContentSize()
    }
    // Off, the field takes no clicks or keys, so nothing typed there is saved.
    let isOff = restriction != nil
    view.isEditable = !isOff
    view.isSelectable = !isOff
    view.textColor = restriction == nil ? .textColor : .disabledControlTextColor
    view.setAccessibilityHelp(restriction ?? "Command-Return adds it as a review comment.")
    model.fieldTextReplaced = { [weak view] text in
      if let view, view.string != text { view.replaceText(text) }
    }
    model.fieldLeft = { [weak view] in
      if let view, view.window?.firstResponder === view { view.onCancel?() }
    }
    view.onSubmit = { [model] in
      guard !isOff else { return }
      Task { await model.submitTapped() }
    }
    view.onCancel = { [model, weak view] in
      model.escapePressed()
      // With no diff on screen to take the keys, such as beside an image, the field still gives them up.
      if let view, view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
    if isOff, view.window?.firstResponder === view {
      // The diff takes the keys on the next turn, when SwiftUI has finished this update.
      DispatchQueue.main.async { [weak view] in
        guard let view, !view.isEditable, view.window?.firstResponder === view else { return }
        view.onCancel?()
      }
    }
    if view.string != text { view.replaceText(text) }
    // A request made while the inspector was closed is answered when the field appears, and only once.
    if focusRequest != model.answeredFocusRequest {
      model.answeredFocusRequest = focusRequest
      if restriction == nil { view.takeFocus() }
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
    guard let view = nsView.documentView as? CommentTextView else { return nil }
    let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 280, height: 24)).width
    return CGSize(width: width, height: view.height(forWidth: width, maximumLines: Self.maximumLines))
  }

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: NoteTextEditor

    init(parent: NoteTextEditor) {
      self.parent = parent
    }

    func textDidChange(_ notification: Notification) {
      guard let view = notification.object as? CommentTextView else { return }
      parent.text = view.string
      view.enclosingScrollView?.invalidateIntrinsicContentSize()
    }
  }
}

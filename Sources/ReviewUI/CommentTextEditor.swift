import AppKit
import SwiftUI

/// A multi-line field for Markdown: Return adds a line, Command-Return saves, and Escape cancels.
///
/// It is an `NSTextView`, not a SwiftUI `TextField`, so those keys behave exactly so. It never draws its own
/// background: a text view that does, inside the diff's scroll view, makes the system allocate about 240 MB
/// of transient buffers whenever content moves (docs/tech-stack.md, "Inline threads").
struct CommentTextEditor: NSViewRepresentable {
  let prompt: String
  @Binding var text: String
  let focusOnAppear: Bool
  /// Increases to put the keys in the field again, such as after a warning about unsaved text (issue #61).
  var focusRequest = 0
  let submit: () -> Void
  let cancel: () -> Void

  func makeNSView(context: Context) -> CommentTextView {
    let view = CommentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    view.fontSize = (CommentTextView.standardFontSize * context.environment.commentTextScale).rounded()
    view.string = text
    view.prompt = prompt
    view.delegate = context.coordinator
    view.wantsFocusWhenShown = focusOnAppear
    view.onSubmit = submit
    view.onCancel = cancel
    context.coordinator.focusRequest = focusRequest
    return view
  }

  func updateNSView(_ view: CommentTextView, context: Context) {
    context.coordinator.parent = self
    // The text follows the diff's size, in a composer that is open when it changes too.
    let fontSize = (CommentTextView.standardFontSize * context.environment.commentTextScale).rounded()
    if view.fontSize != fontSize {
      view.fontSize = fontSize
      view.invalidateIntrinsicContentSize()
    }
    view.onSubmit = submit
    view.onCancel = cancel
    if focusRequest != context.coordinator.focusRequest {
      context.coordinator.focusRequest = focusRequest
      view.takeFocus()
    }
    if view.prompt != prompt {
      view.prompt = prompt
      view.needsDisplay = true
    }
    // Only an outside change, such as clearing after a reply, replaces the text and its selection.
    if view.string != text {
      view.string = text
      view.invalidateIntrinsicContentSize()
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: CommentTextView, context: Context) -> CGSize? {
    let width = proposal.width ?? 300
    return CGSize(width: width, height: view.height(forWidth: width))
  }

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: CommentTextEditor
    /// The focus request the field last answered.
    var focusRequest = 0

    init(parent: CommentTextEditor) {
      self.parent = parent
    }

    func textDidChange(_ notification: Notification) {
      guard let view = notification.object as? CommentTextView else { return }
      parent.text = view.string
      view.invalidateIntrinsicContentSize()
    }
  }
}

/// The text view behind ``CommentTextEditor``.
final class CommentTextView: NSTextView {
  var prompt = "" {
    didSet { setAccessibilityPlaceholderValue(prompt) }
  }
  var onSubmit: (() -> Void)?
  var onCancel: (() -> Void)?
  /// Takes the keys when it first joins a window, as a new composer does.
  var wantsFocusWhenShown = false
  static let standardFontSize: CGFloat = 12
  /// The text's size: 12 points at the standard size, scaled with the diff's text.
  var fontSize = standardFontSize {
    didSet {
      guard fontSize != oldValue else { return }
      font = .systemFont(ofSize: fontSize)
      needsDisplay = true
    }
  }
  private static let inset = NSSize(width: 6, height: 6)

  override init(frame: NSRect, textContainer: NSTextContainer?) {
    super.init(frame: frame, textContainer: textContainer)
    configure()
  }

  override convenience init(frame: NSRect) {
    // TextKit 1, so the height for a width can be measured directly.
    let storage = NSTextStorage()
    let manager = NSLayoutManager()
    storage.addLayoutManager(manager)
    let container = NSTextContainer(size: NSSize(width: frame.width, height: .greatestFiniteMagnitude))
    container.widthTracksTextView = true
    manager.addTextContainer(container)
    self.init(frame: frame, textContainer: container)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  private func configure() {
    isRichText = false
    importsGraphics = false
    allowsUndo = true
    drawsBackground = false
    font = .systemFont(ofSize: fontSize)
    textColor = .textColor
    textContainerInset = Self.inset
    isVerticallyResizable = false
    isHorizontallyResizable = false
    // Comments hold code, so quotes and dashes stay as typed.
    isAutomaticQuoteSubstitutionEnabled = false
    isAutomaticDashSubstitutionEnabled = false
    isAutomaticTextReplacementEnabled = false
    isContinuousSpellCheckingEnabled = true
    // No Writing Tools. The system floats a button beside the field, and a thread moves by its container's
    // origin as rows above it grow, so the field's own frame never changes and the button was left behind
    // where the field had been. `.limited` still shows it.
    writingToolsBehavior = .none
    wantsLayer = true
    layer?.cornerRadius = 4
    layer?.borderWidth = 1
    updateColors()
  }

  /// Takes the keys now if the field is in a window, or when it joins one. A hidden field never does: the diff
  /// keeps a hidden copy of a thread that is open in the inspector (issue #77).
  func takeFocus() {
    guard let window else {
      wantsFocusWhenShown = true
      return
    }
    // A thread that was collapsed is still laying out its field, so focus moves on the next turn.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window === window, !self.isHiddenOrHasHiddenAncestor else { return }
      window.makeFirstResponder(self)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard wantsFocusWhenShown, let window else { return }
    wantsFocusWhenShown = false
    // The hosting view finishes joining the window in this pass, so focus moves on the next turn.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window === window, !self.isHiddenOrHasHiddenAncestor else { return }
      window.makeFirstResponder(self)
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateColors()
  }

  /// The background is a layer colour, never drawn by the text view.
  private func updateColors() {
    effectiveAppearance.performAsCurrentDrawingAppearance {
      layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
      layer?.borderColor = NSColor.separatorColor.cgColor
    }
  }

  /// The height that shows every line at a width.
  func height(forWidth width: CGFloat) -> CGFloat {
    guard let container = textContainer, let manager = layoutManager else { return 24 }
    let textWidth = max(10, width - Self.inset.width * 2)
    if container.size.width != textWidth {
      container.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
    }
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container).height
    let line = manager.defaultLineHeight(for: font ?? .systemFont(ofSize: fontSize))
    return ceil(max(used, line) + Self.inset.height * 2)
  }

  /// The height for a width, up to a number of lines. Text past them scrolls.
  func height(forWidth width: CGFloat, maximumLines: Int) -> CGFloat {
    let full = height(forWidth: width)
    // Measuring sets the width the text wraps at, so it is put back to the view's own.
    if bounds.width > 0, bounds.width != width { _ = height(forWidth: bounds.width) }
    let line = layoutManager?.defaultLineHeight(for: font ?? .systemFont(ofSize: fontSize)) ?? fontSize
    return min(full, ceil(line * CGFloat(maximumLines) + Self.inset.height * 2))
  }

  /// Replaces the text from outside, such as clearing a saved note. Undo would otherwise reach into text that is
  /// gone.
  func replaceText(_ text: String) {
    string = text
    undoManager?.removeAllActions(withTarget: self)
    if let textStorage { undoManager?.removeAllActions(withTarget: textStorage) }
    needsDisplay = true
    enclosingScrollView?.invalidateIntrinsicContentSize()
  }

  override var intrinsicContentSize: NSSize {
    NSSize(width: NSView.noIntrinsicMetric, height: height(forWidth: bounds.width))
  }

  override func keyDown(with event: NSEvent) {
    let isReturn = event.keyCode == 36 || event.keyCode == 76
    if isReturn, event.modifierFlags.contains(.command) {
      onSubmit?()
      return
    }
    super.keyDown(with: event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // Command-Return saves this field, not whichever other one the window finds first.
    let isReturn = event.keyCode == 36 || event.keyCode == 76
    if isReturn, event.modifierFlags.contains(.command), window?.firstResponder === self {
      onSubmit?()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  override func cancelOperation(_ sender: Any?) {
    onCancel?()
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard string.isEmpty else { return }
    let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
    (prompt as NSString).draw(
      at: origin, withAttributes: [.font: font ?? .systemFont(ofSize: fontSize), .foregroundColor: NSColor.placeholderTextColor])
  }
}

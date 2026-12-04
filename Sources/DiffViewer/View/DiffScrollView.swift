import AppKit
import Git

/// The diff view: one scroll view whose document view tiles rows. Both sides share it, so their rows stay
/// aligned by construction.
///
/// The view scrolls vertically like any scroll view. Sideways, both sides' text scrolls together while
/// the gutters stay put, so the scroll view hands horizontal gestures to the document view. Content scrolls
/// under the toolbar with the system's scroll edge effect, and the current file's header sticks below it.
public final class DiffScrollView: NSScrollView {
  let diffView: DiffDocumentView
  private let stickyHeader = FileHeaderView(frame: .zero)
  /// True while the view scrolls for a command, such as a file chosen in the sidebar.
  private(set) var isScrollingForCommand = false

  /// The axis a scroll gesture moves along, decided by its first event and kept until it ends.
  private var gestureAxis: NSEvent.GestureAxis?

  public init(model: DiffViewModel, font: DiffFont = .standard, wrapsLines: Bool = false) {
    diffView = DiffDocumentView(model: model, font: font, wrapsLines: wrapsLines)
    super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    hasVerticalScroller = true
    hasHorizontalScroller = false
    autohidesScrollers = true
    drawsBackground = false
    automaticallyAdjustsContentInsets = true
    verticalScrollElasticity = .automatic
    horizontalScrollElasticity = .none
    diffView.scrollView = self
    diffView.autoresizingMask = [.width]
    documentView = diffView
    contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(contentBoundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
    stickyHeader.takesClicks = true
    stickyHeader.fontSize = font.size
    stickyHeader.onComment = { [weak self] file in self?.model.commentOnFile(file) }
    stickyHeader.showsCommentButton = model.allowsComments
    stickyHeader.setAccessibilityElement(false)
    addSubview(stickyHeader)
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  public var model: DiffViewModel { diffView.model }

  /// Forces the increased-contrast palette on or off, for screenshots in development. Nil follows the
  /// system's Increase Contrast setting.
  public static var increasedContrastOverride: Bool? {
    didSet {
      NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
    }
  }

  static var increasesContrast: Bool {
    increasedContrastOverride ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
  }

  /// Vertical scrolling stays responsive although `scrollWheel(with:)` is overridden: the override only
  /// diverts horizontal gestures, which the scroll view does not handle.
  override public class var isCompatibleWithResponsiveScrolling: Bool { true }

  /// Shows another model, such as when the window loads a new document.
  public func setModel(_ model: DiffViewModel) {
    diffView.setModel(model)
  }

  /// The diff's font and size. Changing it redraws every row and keeps the reader's place.
  public var font: DiffFont {
    get { diffView.metrics.diffFont }
    set {
      guard newValue != font else { return }
      stickyHeader.fontSize = newValue.size
      diffView.setFont(newValue)
    }
  }

  /// Whether long lines wrap to the width of their column (issue #44). Changing it keeps the reader's place.
  public var wrapsLines: Bool {
    get { diffView.wrapsLines }
    set { diffView.wrapsLines = newValue }
  }

  /// Makes the diff the first responder, so the cursor keys work at once.
  public func focus() {
    window?.makeFirstResponder(diffView)
  }

  private var hasTakenInitialFocus = false

  override public func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // The diff takes the keys when it first appears, so `j` and `k` work without a click. SwiftUI focuses
    // the sidebar's list during the same pass, so this waits for the next turn of the run loop.
    guard window != nil, !hasTakenInitialFocus else { return }
    hasTakenInitialFocus = true
    DispatchQueue.main.async { [weak self] in
      // Text being typed, such as a note, keeps the keys, or the rest of it would run as diff commands (issue #76).
      guard let self, (self.window?.firstResponder as? NSTextView)?.isEditable != true else { return }
      self.focus()
    }
  }

  // MARK: Geometry

  /// The document y at the top of the visible area, below the toolbar.
  var visibleTop: CGFloat { contentView.bounds.minY + contentInsets.top }

  /// The visible area below the toolbar, in document coordinates.
  var visibleArea: CGRect {
    let bounds = contentView.bounds
    return CGRect(
      x: bounds.minX, y: bounds.minY + contentInsets.top, width: bounds.width,
      height: max(0, bounds.height - contentInsets.top - contentInsets.bottom))
  }

  /// The visible area not covered by the sticky header: where the reader reads.
  var readingViewport: CGRect {
    var area = visibleArea
    let header = diffView.metrics.rows.headerHeight
    area.origin.y += header
    area.size.height = max(0, area.height - header)
    return area
  }

  override public func tile() {
    super.tile()
    diffView.resizeToFit()
    updateStickyHeader()
  }

  @objc private func contentBoundsChanged() {
    // The reader scrolled, so a place held after a font change is theirs to move.
    if !isScrollingForCommand { diffView.heldPlace = nil }
    diffView.tile()
  }

  func documentDidChange() {
    diffView.resizeToFit()
    reflectScrolledClipView(contentView)
    updateStickyHeader()
  }

  // MARK: Scrolling

  /// Scrolls so a document y is at the top of the visible area, within the document's limits.
  func scroll(toVisibleTop y: CGFloat, forCommand: Bool) {
    let limit = max(0, diffView.layout.height - visibleArea.height)
    let top = min(max(0, y), limit).rounded()
    let wasCommand = isScrollingForCommand
    isScrollingForCommand = forCommand
    defer { isScrollingForCommand = wasCommand }
    contentView.scroll(to: NSPoint(x: contentView.bounds.minX, y: top - contentInsets.top))
    reflectScrolledClipView(contentView)
  }

  func reveal(_ reveal: DiffViewModel.Reveal) {
    let layout = diffView.layout
    switch reveal {
    case let .row(row):
      let area = visibleArea
      guard
        let target = layout.scrollTarget(
          revealing: row, viewportTop: area.minY, viewportHeight: area.height,
          topObscured: diffView.metrics.rows.headerHeight, margin: diffView.metrics.lineHeight * 3)
      else { return }
      scroll(toVisibleTop: target, forCommand: true)
    case let .fileHeader(file):
      guard layout.headerRows.indices.contains(file) else { return }
      scroll(toVisibleTop: layout.top(of: layout.headerRows[file]), forCommand: true)
    case let .text(row, side, offset):
      guard let span = diffView.textSpan(row: row, side: side, offset: offset) else {
        self.reveal(.row(row))
        return
      }
      let area = visibleArea
      guard
        let target = layout.scrollTarget(
          revealingFrom: span.lowerBound, to: span.upperBound, viewportTop: area.minY, viewportHeight: area.height,
          topObscured: diffView.metrics.rows.headerHeight, margin: diffView.metrics.lineHeight * 3)
      else { return }
      scroll(toVisibleTop: target, forCommand: true)
    case let .attachment(id):
      guard let frame = diffView.attachmentFrame(id) else { return }
      let area = visibleArea
      guard
        let target = layout.scrollTarget(
          revealingFrom: frame.minY, to: frame.maxY, viewportTop: area.minY, viewportHeight: area.height,
          topObscured: diffView.metrics.rows.headerHeight, margin: diffView.metrics.lineHeight * 2)
      else { return }
      scroll(toVisibleTop: target, forCommand: true)
    }
  }

  /// Vertical gestures scroll the document as usual. Horizontal ones scroll both sides' text.
  ///
  /// A trackpad gesture keeps the axis of its first event, through its momentum, so a slightly diagonal
  /// swipe does not jitter. A mouse wheel decides per event; Shift with a wheel scrolls sideways.
  override public func scrollWheel(with event: NSEvent) {
    let decided: NSEvent.GestureAxis = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? .horizontal : .vertical
    let axis: NSEvent.GestureAxis
    if event.phase == [] && event.momentumPhase == [] {
      axis = decided
    } else {
      if event.phase.contains(.began) || gestureAxis == nil { gestureAxis = decided }
      axis = gestureAxis ?? decided
    }
    guard axis == .horizontal else {
      super.scrollWheel(with: event)
      return
    }
    let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * diffView.metrics.lineHeight
    diffView.scrollHorizontally(to: diffView.horizontalOffset - delta)
  }

  // MARK: Sticky header

  /// Pins the current file's header below the toolbar, pushed up by the next file's header.
  func updateStickyHeader() {
    let top = visibleTop
    guard let sticky = diffView.layout.stickyHeader(atTop: top) else {
      stickyHeader.isHidden = true
      return
    }
    // Above the first row, when the content is pulled down or inline views sit above it, the header
    // follows its row.
    let firstTop = diffView.layout.top(of: 0)
    let offset = top < firstTop ? firstTop - top : sticky.offset
    let height = diffView.metrics.rows.headerHeight
    let rect = CGRect(x: contentView.bounds.minX, y: top + offset, width: contentView.bounds.width, height: height)
    let frame = convert(rect, from: contentView)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    stickyHeader.isHidden = false
    stickyHeader.showsCommentButton = model.allowsComments && model.fileCommentRestriction(sticky.fileIndex) == nil
    if stickyHeader.frame != frame { stickyHeader.frame = frame }
    stickyHeader.configure(diffView.header(forFile: sticky.fileIndex), theme: diffView.renderer.theme)
    CATransaction.commit()
  }
}

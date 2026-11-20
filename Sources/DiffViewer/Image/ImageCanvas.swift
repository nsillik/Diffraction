import AppKit
import Git
import SwiftUI

/// Where image diffs draw: two panes for Two-Up, whose zoom and scroll follow each other, or one for the other
/// modes (see docs/base-features.md, "Image diff").
///
/// Images sit at the top left of their pane, at their size in points, so images of different sizes line up
/// pixel for pixel from that corner. Both panes' documents are as large as the larger image, so the same point
/// in both is the same place. An image with alpha has a checkerboard behind it. Zooming in shows pixels sharply.
/// There is no Liquid Glass here; the canvas is content (see docs/ux.md, "Principles").
public final class ImageCanvas: NSView {
  private let panes = [ImagePane(), ImagePane()]
  private let divider = NSBox()

  private var mode: ImageDiffModel.Mode = .twoUp
  private var sides: [ImageDiffModel.Side] = [.loading, .loading]
  private var oneUpSide: DiffSide = .new
  private var splitFraction: Double = 0.5
  private var isSyncing = false
  /// Whether the images were fitted to the view yet, which happens once they first load for each file. A refresh
  /// of the same file keeps the reader's zoom.
  private var hasPlacedImages = false
  private var path: String?
  private var fitRequest = 0
  private var actualSizeRequest = 0

  public override init(frame: NSRect) {
    super.init(frame: frame)
    // A plain line in the separator colour, which follows the appearance.
    divider.boxType = .custom
    divider.borderWidth = 0
    divider.fillColor = .separatorColor
    addSubview(divider)
    for pane in panes {
      addSubview(pane)
      pane.contentView.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(paneMoved(_:)), name: NSView.boundsDidChangeNotification, object: pane.contentView)
      pane.splitMoved = { [weak self] fraction in self?.splitMoved?(fraction) }
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  public override var isFlipped: Bool { true }

  /// Called when the reader presses Space in the canvas, which switches One-Up's side. The canvas takes the
  /// keys only once clicked, so Space typed in a field elsewhere never reaches it.
  var spacePressed: (() -> Void)?
  /// Called when the reader drags Split's divider, or moves it with the arrow keys, with its new place.
  var splitMoved: ((Double) -> Void)?

  /// Whether a key press in an image was the mode's own: Space in One-Up switches the side, and the left and right
  /// arrows in Split move the divider, by a hundredth of the width, or a tenth with Shift.
  func handleKey(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
    switch mode {
    case .oneUp where event.charactersIgnoringModifiers == " " && modifiers.isEmpty:
      spacePressed?()
      return true
    case .split where modifiers.isEmpty || modifiers == .shift:
      let step = modifiers == .shift ? 0.1 : 0.01
      switch event.specialKey {
      case .leftArrow?: splitMoved?(max(0, splitFraction - step))
      case .rightArrow?: splitMoved?(min(1, splitFraction + step))
      default: return false
      }
      return true
    default:
      return false
    }
  }

  /// Shows the model's sides in its mode. The requests fit the images to the view, or show them at their size.
  func update(
    path: String, old: ImageDiffModel.Side, new: ImageDiffModel.Side, change: ImageDiffModel.Change,
    mode: ImageDiffModel.Mode, oneUpSide: DiffSide, splitFraction: Double, fitRequest: Int, actualSizeRequest: Int
  ) {
    if path != self.path {
      self.path = path
      hasPlacedImages = false
    }
    let layoutChanged = mode != self.mode || (mode == .oneUp && oneUpSide != self.oneUpSide)
    self.mode = mode
    self.oneUpSide = oneUpSide
    self.splitFraction = splitFraction
    sides = [old, new]
    let canvas = canvasSize
    switch mode {
    case .twoUp:
      panes[0].show(old, canvas: canvas, label: "old")
      panes[1].show(new, canvas: canvas, label: "new")
    case .oneUp:
      panes[0].show(oneUpSide == .old ? old : new, canvas: canvas, label: oneUpSide == .old ? "old" : "new")
    case .difference:
      panes[0].showDifference(change, old: old, new: new, canvas: canvas)
    case .split:
      panes[0].showSplit(old: old, new: new, fraction: splitFraction, canvas: canvas)
    }
    // The second pane is Two-Up's alone. Hidden, it lets go of its image, so a pair it showed is freed.
    if mode != .twoUp { panes[1].clear(canvas: canvas) }
    panes[1].isHidden = mode != .twoUp
    divider.isHidden = mode != .twoUp
    if layoutChanged { needsLayout = true }
    if !hasPlacedImages, old != .loading, new != .loading, canvas != .zero {
      hasPlacedImages = true
      layoutSubtreeIfNeeded()
      fitIfLarger()
    }
    if fitRequest != self.fitRequest {
      self.fitRequest = fitRequest
      fit()
    }
    if actualSizeRequest != self.actualSizeRequest {
      self.actualSizeRequest = actualSizeRequest
      zoom(to: 1)
    }
    setAccessibilityLabel(accessibilityDescription)
  }

  /// The larger of the two images, in points.
  private var canvasSize: CGSize {
    let sizes = sides.compactMap { $0.image?.pointSize }
    return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
  }

  public override func layout() {
    super.layout()
    switch mode {
    case .twoUp:
      let half = (bounds.width - 1) / 2
      panes[0].frame = CGRect(x: 0, y: 0, width: half.rounded(.down), height: bounds.height)
      divider.frame = CGRect(x: half.rounded(.down), y: 0, width: 1, height: bounds.height)
      panes[1].frame = CGRect(x: half.rounded(.down) + 1, y: 0, width: bounds.width - half.rounded(.down) - 1, height: bounds.height)
    case .oneUp, .difference, .split:
      panes[0].frame = bounds
    }
  }

  /// A large image fits the view; a small one shows at its size, so pixels are not blurred by scaling up.
  private func fitIfLarger() {
    let scale = fitScale
    zoom(to: min(1, scale))
  }

  private func fit() { zoom(to: fitScale) }

  private var fitScale: CGFloat {
    let canvas = canvasSize
    let view = panes[0].contentView.bounds.size
    guard canvas.width > 0, canvas.height > 0, view.width > 0 else { return 1 }
    // The pane's bounds are already magnified, so its frame is the view's size in points.
    let frame = panes[0].frame.size
    return min(frame.width / canvas.width, frame.height / canvas.height)
  }

  private func zoom(to magnification: CGFloat) {
    isSyncing = true
    for pane in panes {
      pane.magnification = magnification
      pane.contentView.scroll(to: .zero)
      pane.reflectScrolledClipView(pane.contentView)
      pane.zoomed()
    }
    isSyncing = false
  }

  /// Two-Up keeps both panes at the same zoom and place: when one moves, the other follows.
  @objc private func paneMoved(_ notification: Notification) {
    guard let clip = notification.object as? NSClipView, let source = panes.first(where: { $0.contentView === clip })
    else { return }
    source.zoomed()
    guard mode == .twoUp, !isSyncing, let target = panes.first(where: { $0 !== source }) else { return }
    isSyncing = true
    if target.magnification != source.magnification { target.magnification = source.magnification }
    target.contentView.scroll(to: source.contentView.bounds.origin)
    target.reflectScrolledClipView(target.contentView)
    target.zoomed()
    isSyncing = false
  }

  private var accessibilityDescription: String {
    func describe(_ side: ImageDiffModel.Side, _ name: String) -> String {
      switch side {
      case .loading: "\(name) image loading"
      case .none: "no \(name) image"
      case let .failed(message): "\(name) image: \(message)"
      case let .loaded(image): "\(name) image, \(Int(image.pixelSize.width)) by \(Int(image.pixelSize.height)) pixels"
      }
    }
    switch mode {
    case .twoUp: return "Two-Up: \(describe(sides[0], "old")), \(describe(sides[1], "new"))"
    case .oneUp:
      return "One-Up: \(describe(oneUpSide == .old ? sides[0] : sides[1], oneUpSide == .old ? "old" : "new"))"
    case .difference:
      return "Difference: changed pixels in red"
    case .split:
      return "Split: old image left of the divider, new image right of it, at \(Int((splitFraction * 100).rounded())) percent. Left and right arrows move it."
    }
  }
}

/// One image in a magnifying scroll view, with a note in place of an image that is missing or failed.
final class ImagePane: NSScrollView {
  private let document = ImageDocument()
  private let note = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    hasVerticalScroller = true
    hasHorizontalScroller = true
    autohidesScrollers = true
    allowsMagnification = true
    minMagnification = 0.02
    maxMagnification = 64
    // The neutral canvas Preview uses, light or dark with the appearance, so neither image's edges blend in.
    drawsBackground = true
    backgroundColor = .underPageBackgroundColor
    documentView = document
    note.alignment = .center
    // A note can be long, such as how to download an image from Git LFS, so it wraps.
    note.lineBreakMode = .byWordWrapping
    note.maximumNumberOfLines = 0
    note.textColor = .secondaryLabelColor
    note.font = .systemFont(ofSize: NSFont.systemFontSize)
    note.isHidden = true
    addSubview(note)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// Called when the reader drags Split's divider, with its new place from 0 to 1.
  var splitMoved: ((Double) -> Void)? {
    get { document.splitMoved }
    set { document.splitMoved = newValue }
  }

  /// Keeps lines drawn over the images one screen point wide at any zoom.
  func zoomed() { document.zoomed(to: magnification) }

  func show(_ side: ImageDiffModel.Side, canvas: CGSize, label: String) {
    if let image = side.image {
      show(.image(image), canvas: canvas)
    } else {
      show(.nothing, canvas: canvas, note: Self.note(for: side, label: label))
    }
  }

  /// Shows nothing, and holds no image.
  func clear(canvas: CGSize) { show(.nothing, canvas: canvas) }

  /// Difference: the highlight once the comparison is done, or why there is none.
  func showDifference(_ change: ImageDiffModel.Change, old: ImageDiffModel.Side, new: ImageDiffModel.Side, canvas: CGSize) {
    if let missing = Self.missingSide(old: old, new: new) {
      show(.nothing, canvas: canvas, note: missing)
      return
    }
    switch change {
    case let .compared(change):
      let scale = CGFloat(new.image?.scale ?? 1)
      let size = CGSize(width: change.pixelSize.width / scale, height: change.pixelSize.height / scale)
      let box = change.bounds.map {
        CGRect(x: $0.minX / scale, y: $0.minY / scale, width: $0.width / scale, height: $0.height / scale)
      }
      show(.highlight(change.highlight, size: size, box: box), canvas: canvas)
    case .comparing, .notCompared:
      show(.nothing, canvas: canvas, note: "Comparing the images\u{2026}")
    case let .failed(message):
      show(.nothing, canvas: canvas, note: message)
    }
  }

  /// Split: old left of the divider and new right of it.
  func showSplit(old: ImageDiffModel.Side, new: ImageDiffModel.Side, fraction: Double, canvas: CGSize) {
    if let missing = Self.missingSide(old: old, new: new) {
      show(.nothing, canvas: canvas, note: missing)
    } else if let oldImage = old.image, let newImage = new.image {
      show(.split(oldImage, newImage, fraction: CGFloat(fraction)), canvas: canvas)
    } else {
      show(.nothing, canvas: canvas, note: old.image == nil ? Self.note(for: old, label: "old") : Self.note(for: new, label: "new"))
    }
  }

  private func show(_ content: ImageDocument.Content, canvas: CGSize, note text: String? = nil) {
    document.show(content, canvas: canvas)
    note.stringValue = text ?? ""
    note.isHidden = text == nil
    needsLayout = true
  }

  private static func note(for side: ImageDiffModel.Side, label: String) -> String {
    switch side {
    case .loading: "Loading the \(label) image\u{2026}"
    case .none: label == "old" ? "No old image: the file was added." : "No new image: the file was deleted."
    case let .failed(message): message
    case .loaded: ""
    }
  }

  /// Why a mode that compares the sides has nothing to show, when a side is missing or could not be shown,
  /// such as one in Git LFS that is not downloaded.
  private static func missingSide(old: ImageDiffModel.Side, new: ImageDiffModel.Side) -> String? {
    if old == .none { return "The file was added, so there is no old image to compare." }
    if new == .none { return "The file was deleted, so there is no new image to compare." }
    if case let .failed(message) = old { return "The old image cannot be shown, so there is nothing to compare. \(message)" }
    if case let .failed(message) = new { return "The new image cannot be shown, so there is nothing to compare. \(message)" }
    return nil
  }

  override func tile() {
    super.tile()
    document.fill(contentView.bounds.size)
    let width = max(40, min(520, bounds.width - 32))
    note.preferredMaxLayoutWidth = width
    let size = note.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
    note.frame = CGRect(
      x: max(8, (bounds.width - size.width) / 2), y: max(8, (bounds.height - size.height) / 2),
      width: min(size.width, bounds.width - 16), height: size.height)
  }
}

/// The scroll view's document: a checkerboard behind an image with alpha, and the image, at the top left. Split
/// adds the new image over the old, clipped right of a divider; Difference adds a box around the change.
final class ImageDocument: NSView {
  /// What the document shows.
  enum Content {
    case nothing
    case image(DecodedImage)
    case split(DecodedImage, DecodedImage, fraction: CGFloat)
    /// Difference's image, drawn at `size` in points, and the changed pixels' box in points.
    case highlight(CGImage, size: CGSize, box: CGRect?)
  }

  private let checkerboard = CALayer()
  private let imageLayer = CALayer()
  /// Split's new image, clipped by `splitClip` to the right of the divider. The old image, in `imageLayer`, is
  /// clipped by `oldClip` to its left, so neither shows on the other's side.
  private let splitLayer = CALayer()
  private let splitClip = CALayer()
  private let oldClip = CALayer()
  private let splitLine = CALayer()
  private let box = CAShapeLayer()

  private var content: Content = .nothing
  private var magnification: CGFloat = 1
  var splitMoved: ((Double) -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    for layer in [checkerboard, imageLayer, splitLayer, splitLine, box] { self.layer?.addSublayer(layer) }
    // Zoomed in, each pixel is a sharp square; zoomed out, the image is smoothed.
    for layer in [imageLayer, splitLayer] {
      layer.magnificationFilter = .nearest
      layer.minificationFilter = .trilinear
    }
    checkerboard.backgroundColor = Self.checkerColor
    splitClip.backgroundColor = .black
    oldClip.backgroundColor = .black
    splitLayer.mask = splitClip
    splitLine.backgroundColor = NSColor.white.cgColor
    splitLine.shadowColor = .black
    splitLine.shadowOpacity = 0.6
    splitLine.shadowRadius = 1
    splitLine.shadowOffset = .zero
    box.fillColor = nil
    box.strokeColor = NSColor.systemRed.cgColor
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }

  // A click in an image gives it the keys, so Space switches One-Up's side there and nowhere else.
  override var acceptsFirstResponder: Bool { true }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    guard case .split = content, let window else {
      super.mouseDown(with: event)
      return
    }
    // Track the drag here, as the diff's selection does, until the button comes up.
    moveSplit(to: event)
    while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      moveSplit(to: next)
      if next.type == .leftMouseUp { break }
    }
  }

  /// In Split, a click or drag anywhere puts the divider under the pointer.
  private func moveSplit(to event: NSEvent) {
    guard canvas.width > 0 else { return }
    let x = convert(event.locationInWindow, from: nil).x
    splitMoved?(Double(min(1, max(0, x / canvas.width))))
  }

  override func resetCursorRects() {
    if case .split = content { addCursorRect(CGRect(origin: .zero, size: canvas), cursor: .resizeLeftRight) }
  }

  override func keyDown(with event: NSEvent) {
    var view = superview
    while let current = view, !(current is ImageCanvas) { view = current.superview }
    if let canvas = view as? ImageCanvas, canvas.handleKey(event) { return }
    super.keyDown(with: event)
  }

  /// The images' size, which the document is at least as large as.
  private var canvas: CGSize = .zero
  /// The pane's visible size, in the document's coordinates, which the document also fills, so a click anywhere in
  /// the pane lands on it.
  private var visible: CGSize = .zero

  func fill(_ visible: CGSize) {
    self.visible = visible
    resize()
  }

  private func resize() {
    let size = CGSize(width: max(canvas.width, visible.width), height: max(canvas.height, visible.height))
    if frame.size != size { setFrameSize(size) }
  }

  func zoomed(to magnification: CGFloat) {
    guard magnification > 0, magnification != self.magnification else { return }
    self.magnification = magnification
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    placeLines()
    CATransaction.commit()
  }

  func show(_ content: Content, canvas: CGSize) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let wasSplit = if case .split = self.content { true } else { false }
    self.content = content
    self.canvas = canvas
    resize()
    imageLayer.isHidden = true
    splitLayer.isHidden = true
    splitLine.isHidden = true
    checkerboard.isHidden = true
    box.isHidden = true
    imageLayer.mask = nil
    switch content {
    case .nothing:
      imageLayer.contents = nil
      splitLayer.contents = nil
    case let .image(image):
      place(imageLayer, image.image, in: CGRect(origin: .zero, size: image.pointSize))
      splitLayer.contents = nil
      showCheckerboard(image.hasAlpha, in: imageLayer.frame)
    case let .split(old, new, _):
      place(imageLayer, old.image, in: CGRect(origin: .zero, size: old.pointSize))
      imageLayer.mask = oldClip
      place(splitLayer, new.image, in: CGRect(origin: .zero, size: new.pointSize))
      splitLine.isHidden = false
      showCheckerboard(old.hasAlpha || new.hasAlpha, in: CGRect(origin: .zero, size: canvas))
    case let .highlight(image, size, box):
      place(imageLayer, image, in: CGRect(origin: .zero, size: size))
      splitLayer.contents = nil
      self.box.isHidden = box == nil
    }
    placeLines()
    CATransaction.commit()
    let isSplit = if case .split = content { true } else { false }
    if isSplit != wasSplit { window?.invalidateCursorRects(for: self) }
  }

  private func place(_ layer: CALayer, _ image: CGImage, in rect: CGRect) {
    if (layer.contents as AnyObject?) !== image { layer.contents = image }
    layer.frame = rect
    layer.isHidden = false
  }

  private func showCheckerboard(_ shows: Bool, in rect: CGRect) {
    checkerboard.frame = rect
    checkerboard.isHidden = !shows
  }

  /// Split's divider and clip, and Difference's box, whose lines stay one screen point wide at any zoom.
  private func placeLines() {
    let line = 1 / magnification
    switch content {
    case let .split(_, _, fraction):
      let x = (canvas.width * fraction).rounded()
      splitClip.frame = CGRect(x: x, y: 0, width: max(0, splitLayer.bounds.width - x), height: splitLayer.bounds.height)
      oldClip.frame = CGRect(x: 0, y: 0, width: min(x, imageLayer.bounds.width), height: imageLayer.bounds.height)
      splitLine.frame = CGRect(x: x - line / 2, y: 0, width: line, height: canvas.height)
      splitLine.shadowRadius = line
    case let .highlight(_, _, rect?):
      // Outset by two points on screen, so the box surrounds even a single pixel's change without covering it.
      let outset = rect.insetBy(dx: -2 * line, dy: -2 * line)
      box.lineWidth = 1.5 * line
      box.path = CGPath(rect: outset, transform: nil)
    default:
      break
    }
  }

  /// Light and dark grey squares of eight points, the usual sign of transparency.
  static let checkerColor: CGColor = {
    let tile = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
      NSColor(white: 0.8, alpha: 1).setFill()
      rect.fill()
      NSColor(white: 0.6, alpha: 1).setFill()
      NSRect(x: 0, y: 0, width: 8, height: 8).fill()
      NSRect(x: 8, y: 8, width: 8, height: 8).fill()
      return true
    }
    return NSColor(patternImage: tile).cgColor
  }()
}

/// The canvas for SwiftUI.
public struct ImageCanvasView: NSViewRepresentable {
  let model: ImageDiffModel

  public init(model: ImageDiffModel) {
    self.model = model
  }

  public func makeNSView(context: Context) -> ImageCanvas {
    ImageCanvas(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
  }

  public func updateNSView(_ canvas: ImageCanvas, context: Context) {
    canvas.spacePressed = { [weak model] in model?.toggleSide() }
    canvas.splitMoved = { [weak model] fraction in model?.splitFraction = fraction }
    canvas.update(
      path: model.path, old: model.old, new: model.new, change: model.change, mode: model.mode,
      oneUpSide: model.oneUpSide, splitFraction: model.splitFraction, fitRequest: model.fitRequest,
      actualSizeRequest: model.actualSizeRequest)
  }
}

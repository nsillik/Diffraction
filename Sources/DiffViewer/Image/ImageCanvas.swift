import AppKit
import Git
import SwiftUI

/// Where image diffs draw: one pane for One-Up, or two for Two-Up whose zoom and scroll follow each other
/// (see docs/base-features.md, "Image diff").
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
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  public override var isFlipped: Bool { true }

  /// Called when the reader presses Space in the canvas, which switches One-Up's side. The canvas takes the
  /// keys only once clicked, so Space typed in a field elsewhere never reaches it.
  var spacePressed: (() -> Void)?

  /// Whether a key press in an image is Space with no modifier, in One-Up, and switched the side.
  func handleSpace(_ event: NSEvent) -> Bool {
    guard event.charactersIgnoringModifiers == " ", event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
      mode == .oneUp
    else { return false }
    spacePressed?()
    return true
  }

  /// Shows the model's sides in its mode. The requests fit the images to the view, or show them at their size.
  func update(
    path: String, old: ImageDiffModel.Side, new: ImageDiffModel.Side, mode: ImageDiffModel.Mode, oneUpSide: DiffSide,
    fitRequest: Int, actualSizeRequest: Int
  ) {
    if path != self.path {
      self.path = path
      hasPlacedImages = false
    }
    let layoutChanged = mode != self.mode || (mode == .oneUp && oneUpSide != self.oneUpSide)
    self.mode = mode
    self.oneUpSide = oneUpSide
    sides = [old, new]
    let canvas = canvasSize
    switch mode {
    case .twoUp:
      panes[0].show(old, canvas: canvas, label: "old")
      panes[1].show(new, canvas: canvas, label: "new")
    case .oneUp:
      panes[0].show(oneUpSide == .old ? old : new, canvas: canvas, label: oneUpSide == .old ? "old" : "new")
    }
    panes[1].isHidden = mode == .oneUp
    divider.isHidden = mode == .oneUp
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
    case .oneUp:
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
    }
    isSyncing = false
  }

  /// Two-Up keeps both panes at the same zoom and place: when one moves, the other follows.
  @objc private func paneMoved(_ notification: Notification) {
    guard mode == .twoUp, !isSyncing, let clip = notification.object as? NSClipView,
      let source = panes.first(where: { $0.contentView === clip }), let target = panes.first(where: { $0 !== source })
    else { return }
    isSyncing = true
    if target.magnification != source.magnification { target.magnification = source.magnification }
    target.contentView.scroll(to: source.contentView.bounds.origin)
    target.reflectScrolledClipView(target.contentView)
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
    note.textColor = .secondaryLabelColor
    note.font = .systemFont(ofSize: NSFont.systemFontSize)
    note.isHidden = true
    addSubview(note)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func show(_ side: ImageDiffModel.Side, canvas: CGSize, label: String) {
    switch side {
    case let .loaded(image):
      document.show(image, canvas: canvas)
      note.isHidden = true
    case .loading:
      document.show(nil, canvas: canvas)
      note.stringValue = "Loading the \(label) image\u{2026}"
      note.isHidden = false
    case .none:
      document.show(nil, canvas: canvas)
      note.stringValue = label == "old" ? "No old image: the file was added." : "No new image: the file was deleted."
      note.isHidden = false
    case let .failed(message):
      document.show(nil, canvas: canvas)
      note.stringValue = message
      note.isHidden = false
    }
    needsLayout = true
  }

  override func tile() {
    super.tile()
    document.fill(contentView.bounds.size)
    let size = note.fittingSize
    note.frame = CGRect(
      x: max(8, (bounds.width - size.width) / 2), y: max(8, (bounds.height - size.height) / 2),
      width: min(size.width, bounds.width - 16), height: size.height)
  }
}

/// The scroll view's document: a checkerboard behind an image with alpha, and the image, at the top left.
final class ImageDocument: NSView {
  private let checkerboard = CALayer()
  private let imageLayer = CALayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.addSublayer(checkerboard)
    layer?.addSublayer(imageLayer)
    // Zoomed in, each pixel is a sharp square; zoomed out, the image is smoothed.
    imageLayer.magnificationFilter = .nearest
    imageLayer.minificationFilter = .trilinear
    checkerboard.backgroundColor = Self.checkerColor
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }

  // A click in an image gives it the keys, so Space switches One-Up's side there and nowhere else.
  override var acceptsFirstResponder: Bool { true }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    super.mouseDown(with: event)
  }

  override func keyDown(with event: NSEvent) {
    var view = superview
    while let current = view, !(current is ImageCanvas) { view = current.superview }
    if let canvas = view as? ImageCanvas, canvas.handleSpace(event) { return }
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

  func show(_ image: DecodedImage?, canvas: CGSize) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    self.canvas = canvas
    resize()
    if let image {
      let rect = CGRect(origin: .zero, size: image.pointSize)
      imageLayer.contents = image.image
      imageLayer.frame = rect
      checkerboard.frame = rect
      checkerboard.isHidden = !image.hasAlpha
      imageLayer.isHidden = false
    } else {
      imageLayer.contents = nil
      imageLayer.isHidden = true
      checkerboard.isHidden = true
    }
    CATransaction.commit()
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
    canvas.update(
      path: model.path, old: model.old, new: model.new, mode: model.mode, oneUpSide: model.oneUpSide, fitRequest: model.fitRequest,
      actualSizeRequest: model.actualSizeRequest)
  }
}

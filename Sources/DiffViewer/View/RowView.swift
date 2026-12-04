import AppKit
import Git

/// Everything a row view shows, worked out by the document view. Comparing it to what is drawn decides
/// what to redraw, so a row redraws only when something it shows has changed.
struct RowContent {
  var kind: DiffRow.Kind
  var size: CGSize
  /// The row's top in the document, for the phase of the filler stripes.
  var top: CGFloat
  var columns: ColumnLayout
  var cursor: DiffSide?
  var focused: Bool
  /// Unified, the row's line numbers on each side. The row then draws only the side it has text for, across
  /// the whole width, and the other side is not drawn at all rather than drawn as filler.
  var unified: DiffRenderer.UnifiedNumbers?
  /// For line rows: each side's line and text, or nil for filler.
  var old: Side?
  var new: Side?
  /// For collapsed and notice rows.
  var label: String?
  /// For collapsed and notice rows: buttons drawn after the label, such as the ways to show hidden lines.
  var buttons: [RowButton] = []

  struct Side {
    var line: Int
    var role: DiffRow.Role
    var text: DiffRenderer.TextKey
  }

  func side(_ side: DiffSide) -> Side? { side == .old ? old : new }
}

/// One recycled row: a line row's two sides, or a collapsed or notice row across both.
///
/// Flat colours are layer backgrounds, so they cost no bitmap. Only the gutter and the text are bitmaps,
/// and the text sits in its own layer inside a clipping layer, so scrolling sideways moves it without
/// redrawing. The cursor is a layer that is shown or hidden. Events go to the document view.
final class RowView: NSView {
  var rowIndex = 0
  var rowID: RowID?

  private final class SideLayers {
    let background = CALayer()
    let gutter = CALayer()
    let clip = CALayer()
    let text = CALayer()
    var backgroundKey: AnyHashable?
    var gutterKey: DiffRenderer.GutterKey?
    var textKey: DiffRenderer.TextKey?
    var rendered: DiffRenderer.RenderedText?
    /// A very tall wrapped row's text, in tiles by index, from the top. Only tiles near the viewport are kept.
    var tiles: [Int: CALayer] = [:]

    func removeTiles() {
      for tile in tiles.values { tile.removeFromSuperlayer() }
      tiles = [:]
    }
  }

  private let sides = [SideLayers(), SideLayers()]
  private let separator = CALayer()
  private let span = CALayer()
  private let spanLabel = CALayer()
  private let cursorFill = CALayer()
  private let cursorBar = CALayer()
  private var spanKey: AnyHashable?
  private var frameKey: AnyHashable?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    let none: [String: any CAAction] = [
      "position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(),
      "backgroundColor": NSNull(), "frame": NSNull(), "sublayers": NSNull(), "onOrderIn": NSNull(),
      "onOrderOut": NSNull(),
    ]
    let all = [span, spanLabel, separator, cursorFill, cursorBar] + sides.flatMap { [$0.background, $0.gutter, $0.clip, $0.text] }
    for layer in all { layer.actions = none }
    for side in sides {
      side.clip.masksToBounds = true
      side.clip.addSublayer(side.text)
      side.text.anchorPoint = .zero
      // The gutter's bitmap is one line tall, at the top of a wrapped row. Layer gravity is in the layer's own
      // unflipped coordinates, where the top is the bottom of this flipped view.
      side.gutter.contentsGravity = .bottomLeft
      side.background.contentsGravity = .topLeft
    }
    spanLabel.anchorPoint = .zero
    spanLabel.contentsGravity = .topLeft
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() {}
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func makeBackingLayer() -> CALayer {
    let layer = super.makeBackingLayer()
    for side in sides {
      layer.addSublayer(side.background)
      layer.addSublayer(side.gutter)
      layer.addSublayer(side.clip)
    }
    layer.addSublayer(span)
    layer.addSublayer(spanLabel)
    layer.addSublayer(separator)
    layer.addSublayer(cursorFill)
    layer.addSublayer(cursorBar)
    return layer
  }

  /// Brings the layers up to date with `content`, drawing only what differs from last time.
  /// `visible` is the span of the row on screen, from its top, which a very tall wrapped row draws around.
  func update(
    _ content: RowContent, horizontalOffset: CGFloat, scrollableWidth: CGFloat, renderer: DiffRenderer,
    visible: Range<CGFloat>, typeset: (TypesetCache.Key) -> TypesetLine?
  ) {
    guard let layer else { return }
    let theme = renderer.theme
    let palette = theme.palette
    layer.contentsScale = renderer.scale
    layer.backgroundColor = theme.cg(palette.background)
    let isLine = content.kind == .context || content.kind == .change
    let height = content.size.height

    // Geometry.
    let geometry = AnyHashable([
      AnyHashable(content.size.width), AnyHashable(content.size.height), AnyHashable(content.columns.numberWidth),
      AnyHashable(content.columns.unified),
    ])
    if geometry != frameKey {
      frameKey = geometry
      for side in DiffSide.allCases {
        let layers = sides[side.index]
        let column = content.columns.side(side)
        layers.background.frame = CGRect(x: column.minX, y: 0, width: column.width, height: height)
        layers.gutter.frame = CGRect(x: column.minX, y: 0, width: content.columns.gutterWidth, height: height)
        let text = content.columns.text(side)
        layers.clip.frame = CGRect(x: text.minX, y: 0, width: text.width, height: height)
      }
      separator.frame = CGRect(x: content.columns.separatorX, y: 0, width: content.columns.separatorWidth, height: height)
      span.frame = CGRect(origin: .zero, size: content.size)
    }
    separator.backgroundColor = theme.cg(palette.separator)
    separator.isHidden = !isLine || content.unified != nil

    // Line sides.
    for side in DiffSide.allCases {
      let layers = sides[side.index]
      // Unified, a row draws one side only.
      let drawn = isLine && (content.unified == nil || content.side(side) != nil)
      layers.background.isHidden = !drawn
      layers.gutter.isHidden = !drawn
      layers.clip.isHidden = !drawn
      guard drawn else {
        layers.textKey = nil
        continue
      }
      if let cell = content.side(side) {
        updateBackground(layers, key: AnyHashable([AnyHashable("cell"), AnyHashable(cell.role), AnyHashable(theme.generation)])) {
          layers.background.contents = nil
          layers.background.backgroundColor = theme.cg(self.background(for: cell.role, palette: palette))
        }
        // The gutter's bitmap is one line tall; its colour fills the rest of a wrapped row.
        let gutterKey = DiffRenderer.GutterKey(
          line: cell.line, role: cell.role,
          size: CGSize(width: content.columns.gutterWidth, height: min(height, renderer.metrics.lineHeight)),
          numberWidth: content.columns.numberWidth, theme: theme.generation, unified: content.unified)
        if gutterKey != layers.gutterKey {
          layers.gutterKey = gutterKey
          layers.gutter.contents = renderer.gutter(gutterKey)
          layers.gutter.contentsScale = renderer.scale
          layers.gutter.backgroundColor = theme.cg(renderer.gutterBackground(cell.role))
        }
        layers.clip.isHidden = false
        updateText(
          layers, cell: cell, offset: horizontalOffset, scrollableWidth: scrollableWidth, renderer: renderer,
          visible: visible, typeset: typeset)
      } else if height > DiffRenderer.maximumStripedFillerHeight {
        // Beside a very tall wrapped row, filler is a plain fill rather than a bitmap as tall as the row.
        updateBackground(layers, key: AnyHashable([AnyHashable("tall filler"), AnyHashable(theme.generation)])) {
          layers.background.contents = nil
          layers.background.backgroundColor = theme.cg(palette.filler)
        }
        layers.gutter.isHidden = true
        layers.clip.isHidden = true
        layers.textKey = nil
      } else {
        // Taller than a tile, one bitmap a tile tall repeats down the row. A tile is a whole number of stripe
        // periods, so the stripes meet.
        let tileHeight = DiffRenderer.wrappedTileHeight
        let size = CGSize(width: content.columns.side(side).width, height: min(height, tileHeight))
        let fillerKey = DiffRenderer.FillerKey(
          size: size, phase: content.top.truncatingRemainder(dividingBy: DiffRenderer.stripePeriod),
          theme: theme.generation)
        updateBackground(layers, key: AnyHashable([AnyHashable(fillerKey), AnyHashable(height)])) {
          let image = renderer.filler(fillerKey)
          layers.background.backgroundColor = nil
          layers.background.contents = height > tileHeight ? nil : image
          layers.background.contentsScale = renderer.scale
          guard height > tileHeight else { return }
          layers.background.masksToBounds = true
          for top in stride(from: 0, to: height, by: tileHeight) {
            let tile = CALayer()
            tile.anchorPoint = .zero
            tile.contents = image
            tile.contentsScale = renderer.scale
            tile.bounds = CGRect(origin: .zero, size: size)
            tile.position = CGPoint(x: 0, y: top)
            layers.background.addSublayer(tile)
          }
        }
        layers.gutter.isHidden = true
        layers.clip.isHidden = true
        layers.textKey = nil
      }
    }

    // Collapsed and notice rows span both sides.
    span.isHidden = isLine
    spanLabel.isHidden = isLine
    if !isLine {
      let background = content.kind == .collapsed ? palette.collapsedBackground : palette.background
      span.backgroundColor = theme.cg(background)
      let x = content.columns.gutterWidth + renderer.metrics.textInset
      let labelSize = CGSize(width: max(0, content.size.width - x), height: height)
      let key = AnyHashable([
        AnyHashable(content.label ?? ""), AnyHashable(content.buttons), AnyHashable(labelSize.width), AnyHashable(height),
        AnyHashable(theme.generation),
      ])
      if key != spanKey {
        spanKey = key
        let image = content.label.flatMap { label in
          content.buttons.isEmpty
            ? renderer.label(label, size: labelSize)
            : renderer.collapsed(label, buttons: content.buttons, size: labelSize)
        }
        spanLabel.contents = image
        spanLabel.contentsScale = renderer.scale
        let width = image.map { CGFloat($0.width) / renderer.scale } ?? 0
        spanLabel.frame = CGRect(x: x, y: 0, width: width, height: height)
      }
    } else {
      spanKey = nil
    }

    // The cursor: a tint over its side, or over the whole row for rows that span both sides, and a bar at
    // the side's leading edge.
    if let cursor = content.cursor {
      let column = isLine ? content.columns.side(cursor) : CGRect(origin: .zero, size: content.size)
      cursorFill.frame = CGRect(x: column.minX, y: 0, width: column.width, height: height)
      cursorFill.backgroundColor = content.focused ? theme.cursorFill : theme.inactiveCursorFill
      // A row that spans both sides, such as a collapsed row with its buttons, has its bar at its leading edge.
      let barX = isLine ? content.columns.side(cursor).minX : 0
      cursorBar.frame = CGRect(x: barX, y: 0, width: 3, height: height)
      cursorBar.backgroundColor = content.focused ? theme.accent : theme.inactiveCursorBar
      cursorFill.isHidden = false
      cursorBar.isHidden = false
    } else {
      cursorFill.isHidden = true
      cursorBar.isHidden = true
    }
  }

  private func updateBackground(_ layers: SideLayers, key: AnyHashable, _ apply: () -> Void) {
    guard key != layers.backgroundKey else { return }
    layers.backgroundKey = key
    layers.background.sublayers = nil
    apply()
  }

  private func background(for role: DiffRow.Role, palette: DiffPalette) -> RGB {
    switch role {
    case .context: palette.background
    case .added: palette.addedBackground
    case .removed: palette.removedBackground
    }
  }

  private func updateText(
    _ layers: SideLayers, cell: RowContent.Side, offset: CGFloat, scrollableWidth: CGFloat, renderer: DiffRenderer,
    visible: Range<CGFloat>, typeset: (TypesetCache.Key) -> TypesetLine?
  ) {
    if let wrap = cell.text.wrap {
      updateWrappedText(layers, cell: cell, wrap: wrap, renderer: renderer, visible: visible, typeset: typeset)
      return
    }
    layers.removeTiles()
    let visibleWidth = layers.clip.bounds.width
    let lineOffset = offset
    let inset = renderer.metrics.textInset
    var needsDraw = cell.text != layers.textKey
    if !needsDraw, let rendered = layers.rendered, !rendered.isComplete {
      needsDraw = lineOffset - inset < rendered.minX || lineOffset - inset + visibleWidth > rendered.maxX
    }
    if needsDraw {
      var line: TypesetLine?
      if case let .line(drawn) = cell.text.content { line = typeset(drawn.key) }
      let rendered = renderer.text(
        cell.text, line: line, visibleMinX: lineOffset - inset, visibleWidth: visibleWidth,
        scrollableWidth: scrollableWidth)
      layers.textKey = cell.text
      layers.rendered = rendered
      layers.text.contents = rendered.image
      layers.text.contentsScale = renderer.scale
      layers.text.bounds = CGRect(x: 0, y: 0, width: rendered.maxX - rendered.minX, height: cell.text.height)
    }
    if let rendered = layers.rendered {
      layers.text.position = CGPoint(x: inset + rendered.minX - lineOffset, y: 0)
    }
  }

  /// Wrapped text fills its column and never scrolls sideways. A row up to
  /// ``DiffRenderer/maximumWholeTextHeight`` tall is one bitmap. A taller one is tiles near `visible`, each drawn
  /// as it comes within half a tile of the viewport and dropped when it is further.
  private func updateWrappedText(
    _ layers: SideLayers, cell: RowContent.Side, wrap: WrappedLine, renderer: DiffRenderer, visible: Range<CGFloat>,
    typeset: (TypesetCache.Key) -> TypesetLine?
  ) {
    let inset = renderer.metrics.textInset
    let width = max(0, layers.clip.bounds.width - inset)
    let changed = cell.text != layers.textKey
    var line: TypesetLine?
    func typesetLine() -> TypesetLine? {
      if line == nil, case let .line(drawn) = cell.text.content { line = typeset(drawn.key) }
      return line
    }
    let height = cell.text.height
    guard height > DiffRenderer.maximumWholeTextHeight else {
      layers.removeTiles()
      guard changed else { return }
      layers.textKey = cell.text
      layers.rendered = DiffRenderer.RenderedText(image: nil, minX: 0, maxX: width, isComplete: true, minY: 0, maxY: height)
      layers.text.contents = renderer.wrappedText(cell.text, wrap: wrap, line: typesetLine(), width: width, span: 0..<height)
      layers.text.contentsScale = renderer.scale
      layers.text.bounds = CGRect(x: 0, y: 0, width: width, height: height)
      layers.text.position = CGPoint(x: inset, y: 0)
      return
    }
    if changed {
      layers.removeTiles()
      layers.textKey = cell.text
      layers.text.contents = nil
      layers.rendered = DiffRenderer.RenderedText(
        image: nil, minX: 0, maxX: width, isComplete: true, minY: 0, maxY: 0, isVerticallyComplete: false)
    }
    let tileHeight = DiffRenderer.wrappedTileHeight
    let wanted = Self.tiles(near: visible, height: height)
    for (index, tile) in layers.tiles where !wanted.contains(index) {
      tile.removeFromSuperlayer()
      layers.tiles[index] = nil
    }
    for index in wanted where layers.tiles[index] == nil {
      let top = CGFloat(index) * tileHeight
      let bottom = min(height, top + tileHeight)
      guard bottom > top else { continue }
      let tile = CALayer()
      tile.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull()]
      tile.anchorPoint = .zero
      tile.contents = renderer.wrappedText(cell.text, wrap: wrap, line: typesetLine(), width: width, span: top..<bottom)
      tile.contentsScale = renderer.scale
      tile.bounds = CGRect(x: 0, y: 0, width: width, height: bottom - top)
      tile.position = CGPoint(x: inset, y: top)
      layers.clip.addSublayer(tile)
      layers.tiles[index] = tile
    }
    // What the tiles cover, so the view knows when scrolling needs more.
    layers.rendered?.minY = CGFloat(wanted.lowerBound) * tileHeight
    layers.rendered?.maxY = min(height, CGFloat(wanted.upperBound + 1) * tileHeight)
  }

  /// The tiles of a very tall wrapped row to keep: those within half a tile of the visible span. A row that
  /// enters the viewport then draws one tile a side, not two.
  static func tiles(near visible: Range<CGFloat>, height: CGFloat) -> ClosedRange<Int> {
    let tileHeight = DiffRenderer.wrappedTileHeight
    let count = max(1, Int(ceil(height / tileHeight)))
    let margin = tileHeight / 2
    let first = min(count - 1, max(0, Int(floor((visible.lowerBound - margin) / tileHeight))))
    let last = min(count - 1, max(first, Int(ceil((visible.upperBound + margin) / tileHeight)) - 1))
    return first...last
  }

  /// Whether a very tall wrapped row needs tiles it has not drawn, for the part on screen. Checked before the
  /// row's content is worked out, which hashes the whole line.
  func needsTextReveal(_ visible: Range<CGFloat>) -> Bool {
    sides.contains { side in
      guard !side.clip.isHidden, let key = side.textKey, key.wrap != nil, key.height > DiffRenderer.maximumWholeTextHeight
      else { return false }
      return Self.tiles(near: visible, height: key.height).contains { side.tiles[$0] == nil }
    }
  }

  /// Draws the tiles of a very tall wrapped row's text that have come near the viewport.
  func revealText(_ visible: Range<CGFloat>, content: RowContent, renderer: DiffRenderer, typeset: (TypesetCache.Key) -> TypesetLine?) {
    for side in DiffSide.allCases {
      guard let cell = content.side(side), let wrap = cell.text.wrap, !sides[side.index].clip.isHidden else { continue }
      updateWrappedText(sides[side.index], cell: cell, wrap: wrap, renderer: renderer, visible: visible, typeset: typeset)
    }
  }

  /// Moves each side's text for a new horizontal offset, redrawing only a very long line's window.
  func scrollText(
    to offset: CGFloat, content: RowContent, scrollableWidth: CGFloat, renderer: DiffRenderer,
    typeset: (TypesetCache.Key) -> TypesetLine?
  ) {
    for side in DiffSide.allCases {
      guard let cell = content.side(side), cell.text.wrap == nil, !sides[side.index].clip.isHidden else { continue }
      updateText(
        sides[side.index], cell: cell, offset: offset, scrollableWidth: scrollableWidth, renderer: renderer,
        visible: 0..<content.size.height, typeset: typeset)
    }
  }

  /// The bytes of every bitmap this row holds, for measurements.
  var bitmapBytes: Int {
    var layers = [spanLabel]
    for side in sides { layers += [side.background, side.gutter, side.text] + side.tiles.values }
    // Tall filler's tiles share one bitmap.
    layers += sides.compactMap { $0.background.sublayers?.first }
    return layers.reduce(0) { total, layer in
      guard let contents = layer.contents else { return total }
      let image = contents as! CGImage
      return total + image.bytesPerRow * image.height
    }
  }

  /// How many tiles of a very tall wrapped row's text a side holds, for tests.
  func textTileCount(_ side: DiffSide) -> Int { sides[side.index].tiles.count }

  /// The text key last drawn on a side, for tests.
  func drawnTextKey(_ side: DiffSide) -> DiffRenderer.TextKey? {
    sides[side.index].clip.isHidden ? nil : sides[side.index].textKey
  }

  /// Forgets what was drawn, so the next update draws everything. Used when a view is reused.
  func reset() {
    for side in sides {
      side.backgroundKey = nil
      side.gutterKey = nil
      side.textKey = nil
      side.rendered = nil
      side.text.contents = nil
      side.removeTiles()
      side.gutter.contents = nil
      side.background.contents = nil
      side.background.sublayers = nil
    }
    spanKey = nil
    frameKey = nil
    spanLabel.contents = nil
  }
}

extension DiffSide {
  var index: Int { self == .old ? 0 : 1 }
}

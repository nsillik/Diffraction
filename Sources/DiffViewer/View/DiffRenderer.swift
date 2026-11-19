import AppKit
import CoreText
import Git
import Highlighting

/// Draws the bitmaps rows are made of: gutters, text, filler hatching, and the labels of collapsed and
/// notice rows. One per view, holding the theme, fonts, and caches they share.
final class DiffRenderer {
  private(set) var metrics: DiffMetrics
  private(set) var theme: ResolvedTheme
  private(set) var attributes: TextAttributes
  let typeset = TypesetCache()
  private var numbers: [Int: CTLine] = [:]
  private var marks: [DiffRow.Role: CTLine] = [:]
  private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
  var scale: CGFloat = 2
  /// Bitmaps drawn so far, for measurements.
  private(set) var bitmapsDrawn = 0

  /// Text bitmaps up to this wide hold the whole line, so scrolling sideways only moves them. Wider lines
  /// draw a window around the viewport and redraw when it is left.
  static let maximumWholeLineWidth: CGFloat = 4_096
  /// Wrapped text up to this tall is drawn whole. A taller row, such as a long minified line wrapped, draws a
  /// window around the viewport and redraws when it is left.
  static let maximumWholeTextHeight: CGFloat = 4_096

  init(metrics: DiffMetrics, theme: ResolvedTheme) {
    self.metrics = metrics
    self.theme = theme
    attributes = TextAttributes(metrics: metrics, theme: theme)
  }

  func setTheme(_ theme: ResolvedTheme) {
    self.theme = theme
    attributes = TextAttributes(metrics: metrics, theme: theme)
    typeset.removeAll()
    numbers = [:]
    marks = [:]
  }

  /// Draws with another font or size from now on. Typeset lines and drawn numbers are dropped.
  func setMetrics(_ metrics: DiffMetrics) {
    self.metrics = metrics
    attributes = TextAttributes(metrics: metrics, theme: theme)
    typeset.removeAll()
    numbers = [:]
    marks = [:]
  }

  // MARK: Bitmaps

  /// Draws into a bitmap in points, with y increasing downward and text right side up.
  func image(size: CGSize, opaque: Bool, _ draw: (CGContext) -> Void) -> CGImage? {
    let width = Int(ceil(size.width * scale))
    let height = Int(ceil(size.height * scale))
    guard width > 0, height > 0 else { return nil }
    bitmapsDrawn += 1
    let alpha = opaque ? CGImageAlphaInfo.noneSkipFirst : CGImageAlphaInfo.premultipliedFirst
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
        bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    draw(context)
    return context.makeImage()
  }

  // MARK: Gutter

  struct GutterKey: Hashable {
    var line: Int
    var role: DiffRow.Role
    var size: CGSize
    var numberWidth: CGFloat
    var theme: Int
    /// Unified, the row's line numbers on each side, drawn in two columns, old first.
    var unified: UnifiedNumbers?
  }

  struct UnifiedNumbers: Hashable {
    var old: Int?
    var new: Int?
  }

  /// The colour behind a gutter of a line of this role.
  func gutterBackground(_ role: DiffRow.Role) -> RGB {
    switch role {
    case .context: theme.palette.background
    case .added: theme.palette.addedGutter
    case .removed: theme.palette.removedGutter
    }
  }

  /// A side's gutter: the line number, right-aligned, then the `+` or `−` mark. Unified, the old and new
  /// numbers each have a column.
  func gutter(_ key: GutterKey) -> CGImage? {
    let background = gutterBackground(key.role)
    return image(size: key.size, opaque: true) { context in
      context.setFillColor(theme.cg(background))
      context.fill(CGRect(origin: .zero, size: key.size))
      // The number and mark sit on a wrapped line's first visual line.
      let baseline = metrics.baseline(inRowOfHeight: min(key.size.height, metrics.lineHeight))
      let columns: [(line: Int?, right: CGFloat)] =
        key.unified.map { [($0.old, key.numberWidth), ($0.new, key.numberWidth * 2)] } ?? [(key.line, key.numberWidth)]
      for column in columns {
        guard let line = column.line else { continue }
        let number = numberLine(line)
        let width = CGFloat(CTLineGetTypographicBounds(number, nil, nil, nil))
        context.textPosition = CGPoint(x: column.right - metrics.numberPadding - width, y: baseline)
        CTLineDraw(number, context)
      }
      let markX = columns.last?.right ?? key.numberWidth
      if let mark = markLine(key.role) {
        let markWidth = CGFloat(CTLineGetTypographicBounds(mark, nil, nil, nil))
        context.textPosition = CGPoint(x: markX + (metrics.markWidth - markWidth) / 2 - 2, y: baseline)
        CTLineDraw(mark, context)
      }
    }
  }

  private func numberLine(_ number: Int) -> CTLine {
    if let line = numbers[number] { return line }
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: String(number),
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): metrics.gutterFont,
          NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.cg(theme.palette.secondaryText),
        ]))
    if numbers.count > 5_000 { numbers.removeAll(keepingCapacity: true) }
    numbers[number] = line
    return line
  }

  private func markLine(_ role: DiffRow.Role) -> CTLine? {
    if let line = marks[role] { return line }
    let text: String
    let color: RGB
    switch role {
    case .context: return nil
    case .added: (text, color) = ("+", theme.palette.addedMark)
    // A true minus sign, which is as wide as the plus.
    case .removed: (text, color) = ("\u{2212}", theme.palette.removedMark)
    }
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: text,
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): metrics.boldFont,
          NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.cg(color),
        ]))
    marks[role] = line
    return line
  }

  // MARK: Filler

  struct FillerKey: Hashable {
    var size: CGSize
    /// The row's top modulo the stripe period, so stripes run on unbroken across rows.
    var phase: CGFloat
    var theme: Int
  }

  static let stripePeriod: CGFloat = 8

  /// A side with no line: a plain fill with diagonal stripes, so filler differs from an empty line by
  /// more than colour.
  func filler(_ key: FillerKey) -> CGImage? {
    image(size: key.size, opaque: true) { context in
      context.setFillColor(theme.cg(theme.palette.filler))
      context.fill(CGRect(origin: .zero, size: key.size))
      context.setStrokeColor(theme.cg(theme.palette.fillerStripe))
      context.setLineWidth(1)
      let period = Self.stripePeriod
      let height = key.size.height
      // Lines where x + documentY is a multiple of the period.
      var x = -key.phase - height
      while x < key.size.width + height {
        context.move(to: CGPoint(x: x, y: 0))
        context.addLine(to: CGPoint(x: x - height, y: height))
        x += period
      }
      context.strokePath()
    }
  }

  // MARK: Labels

  /// One line of secondary text, for collapsed rows and notices.
  func label(_ text: String, size: CGSize, bold: Bool = false) -> CGImage? {
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: text,
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): bold ? metrics.boldFont : metrics.font,
          NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.cg(theme.palette.secondaryText),
        ]))
    let width = min(size.width, ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))) + 2)
    return image(size: CGSize(width: width, height: size.height), opaque: false) { context in
      context.textPosition = CGPoint(x: 0, y: metrics.baseline(inRowOfHeight: size.height))
      CTLineDraw(line, context)
    }
  }

  // MARK: Collapsed rows

  /// Where a collapsed row's label and buttons sit, from the label's leading edge.
  struct CollapsedLayout {
    var label: CTLine
    var buttons: [(button: RowButton, title: CTLine, frame: CGRect)]
    var width: CGFloat
  }

  /// Lays out a collapsed row: its label, then a button for each way to show its lines. Drawing and
  /// hit-testing share it, so a click lands on the button that is drawn.
  func collapsedLayout(label: String, buttons rowButtons: [RowButton], height: CGFloat) -> CollapsedLayout {
    let secondary = theme.cg(theme.palette.secondaryText)
    let text = theme.cg(theme.palette.text)
    func line(_ string: String, color: CGColor) -> CTLine {
      CTLineCreateWithAttributedString(
        NSAttributedString(
          string: string,
          attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): metrics.font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
          ]))
    }
    func width(_ line: CTLine) -> CGFloat { ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))) }
    let labelLine = line(label, color: secondary)
    var x = width(labelLine) + 16
    let buttonHeight = min(height - 4, metrics.lineHeight + 2)
    var buttons: [(RowButton, CTLine, CGRect)] = []
    for button in rowButtons {
      let title = line(button.shortTitle, color: text)
      let frame = CGRect(x: x, y: floor((height - buttonHeight) / 2), width: width(title) + 16, height: buttonHeight)
      buttons.append((button, title, frame))
      x = frame.maxX + 6
    }
    return CollapsedLayout(label: labelLine, buttons: buttons, width: buttons.last.map { $0.2.maxX + 1 } ?? x - 16)
  }

  /// A collapsed row's label and buttons. Buttons are always drawn, so showing lines never depends on hover.
  func collapsed(_ label: String, buttons: [RowButton], size: CGSize) -> CGImage? {
    let layout = collapsedLayout(label: label, buttons: buttons, height: size.height)
    let palette = theme.palette
    return image(size: CGSize(width: min(size.width, layout.width + 2), height: size.height), opaque: false) { context in
      context.textPosition = CGPoint(x: 0, y: metrics.baseline(inRowOfHeight: size.height))
      CTLineDraw(layout.label, context)
      for button in layout.buttons {
        let path = CGPath(roundedRect: button.frame.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 5, cornerHeight: 5, transform: nil)
        context.setFillColor(theme.cg(palette.background))
        context.addPath(path)
        context.fillPath()
        context.setStrokeColor(theme.cg(palette.separator))
        context.setLineWidth(1)
        context.addPath(path)
        context.strokePath()
        context.textPosition = CGPoint(x: button.frame.minX + 8, y: metrics.baseline(inRowOfHeight: size.height))
        CTLineDraw(button.title, context)
      }
    }
  }

  // MARK: Text

  /// What one side's text bitmap shows.
  enum TextContent: Hashable {
    /// A line of text. Two lines draw the same when their fingerprints match, whatever blob they come
    /// from, so a line kept by a refresh does not redraw because its file changed elsewhere.
    case line(Line)
    /// The text has not arrived. The number varies the placeholder's width from line to line.
    case placeholder(line: Int)
    case failed
  }

  /// A line's cache key and a fingerprint of what it draws: its text and its colours.
  struct Line: Hashable {
    var key: TypesetCache.Key
    var fingerprint: Int

    static func == (lhs: Line, rhs: Line) -> Bool { lhs.fingerprint == rhs.fingerprint }
    func hash(into hasher: inout Hasher) { hasher.combine(fingerprint) }
  }

  /// A span of a line highlighted behind its text, such as a word that changed.
  struct TextMark: Hashable {
    var range: Range<Int>
    var style: Style

    enum Style: Hashable {
      case addedWord
      case removedWord
      /// A search match: outlined.
      case match
      /// The current search match: filled and outlined.
      case currentMatch
    }
  }

  struct TextKey: Hashable {
    var content: TextContent
    /// Spans highlighted behind the text, in order.
    var marks: [TextMark] = []
    var selection: Range<Int>?
    var selectionContinues: Bool
    var focused: Bool
    var height: CGFloat
    var theme: Int
    /// Where the line breaks, when lines wrap. The text then fills its column, and does not scroll sideways.
    var wrap: WrappedLine?
  }

  /// A rendered text bitmap and the span of the line it covers, in line coordinates.
  struct RenderedText {
    var image: CGImage?
    var minX: CGFloat
    var maxX: CGFloat
    /// Whether the bitmap holds everything there is to see, so no sideways scroll needs a redraw.
    var isComplete: Bool
    /// The span of a wrapped row the bitmap covers, from the row's top.
    var minY: CGFloat = 0
    var maxY: CGFloat = 0
    /// Whether the bitmap holds the whole wrapped row, so no vertical scroll needs a redraw.
    var isVerticallyComplete = true
  }

  /// The width the text layer must cover: the line, or the whole scrollable width when the selection runs
  /// on past the end of the line.
  func contentWidth(_ key: TextKey, line: TypesetLine?, scrollableWidth: CGFloat) -> CGFloat {
    switch key.content {
    case .line:
      let width = (line?.width ?? 0) + metrics.textInset
      return key.selectionContinues ? max(width + metrics.advance, scrollableWidth) : width
    case let .placeholder(number): return placeholderWidth(number) + metrics.textInset
    case .failed: return metrics.advance * 4
    }
  }

  /// Draws a side's text, or the part of it around the visible span when the line is very long.
  func text(
    _ key: TextKey, line: TypesetLine?, visibleMinX: CGFloat, visibleWidth: CGFloat, scrollableWidth: CGFloat
  ) -> RenderedText {
    let total = contentWidth(key, line: line, scrollableWidth: scrollableWidth)
    var minX: CGFloat = 0
    var maxX = total
    var isComplete = true
    if total > Self.maximumWholeLineWidth {
      minX = max(0, floor(visibleMinX - visibleWidth))
      maxX = min(total, ceil(visibleMinX + visibleWidth * 2))
      isComplete = false
    }
    guard maxX > minX else { return RenderedText(image: nil, minX: 0, maxX: 0, isComplete: true) }
    let size = CGSize(width: maxX - minX, height: key.height)
    let image = image(size: size, opaque: false) { context in
      context.translateBy(x: -minX, y: 0)
      switch key.content {
      case .line:
        guard let line else { return }
        drawMarks(key, line: line, context: context, minX: minX, maxX: maxX)
        drawSelection(key, line: line, context: context, maxX: maxX)
        let baseline = metrics.baseline(inRowOfHeight: key.height)
        for segment in line.segments(overlapping: minX, maxX) {
          context.textPosition = CGPoint(x: segment.x, y: baseline)
          CTLineDraw(line.line(segment), context)
        }
      case let .placeholder(number):
        let height = max(4, floor(metrics.lineHeight * 0.42))
        let rect = CGRect(
          x: 0, y: floor((key.height - height) / 2), width: placeholderWidth(number), height: height)
        context.setFillColor(theme.cg(theme.palette.placeholder))
        context.addPath(CGPath(roundedRect: rect, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
        context.fillPath()
      case .failed:
        // The text could not be loaded. A dash marks each line, and the file header says why.
        let dash = CTLineCreateWithAttributedString(
          NSAttributedString(
            string: "\u{2014}",
            attributes: [
              NSAttributedString.Key(kCTFontAttributeName as String): metrics.font,
              NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.cg(theme.palette.secondaryText),
            ]))
        context.textPosition = CGPoint(x: 0, y: metrics.baseline(inRowOfHeight: key.height))
        CTLineDraw(dash, context)
      }
    }
    return RenderedText(image: image, minX: minX, maxX: maxX, isComplete: isComplete)
  }

  // MARK: Wrapped text

  /// Draws a side's wrapped text: each visual line under the one before, continuation lines after the indent.
  /// A row taller than ``maximumWholeTextHeight`` draws only the visual lines around `visible`, a span from
  /// the row's top.
  func wrappedText(_ key: TextKey, wrap: WrappedLine, line: TypesetLine?, width: CGFloat, visible: Range<CGFloat>)
    -> RenderedText
  {
    let lineHeight = metrics.lineHeight
    var minY: CGFloat = 0
    var maxY = key.height
    var isComplete = true
    if key.height > Self.maximumWholeTextHeight {
      let span = max(lineHeight, visible.upperBound - visible.lowerBound)
      minY = max(0, floor((visible.lowerBound - span) / lineHeight) * lineHeight)
      maxY = min(key.height, ceil((visible.upperBound + span) / lineHeight) * lineHeight)
      isComplete = false
    }
    let width = max(width, metrics.advance)
    guard maxY > minY, let line else {
      return RenderedText(image: nil, minX: 0, maxX: width, isComplete: true, minY: 0, maxY: 0)
    }
    let first = Int(minY / lineHeight)
    let last = min(wrap.lineCount - 1, Int(ceil(maxY / lineHeight)) - 1)
    let image = image(size: CGSize(width: width, height: maxY - minY), opaque: false) { context in
      context.translateBy(x: 0, y: -minY)
      guard first <= last else { return }
      let visuals = (first...last).map { line.visualLine($0, wrap: wrap) }
      drawWrappedMarks(key, visuals: visuals, line: line, context: context)
      drawWrappedSelection(key, visuals: visuals, line: line, width: width, context: context)
      let baseline = metrics.baseline(inRowOfHeight: lineHeight)
      for visual in visuals {
        context.textPosition = CGPoint(x: visual.x, y: baseline + CGFloat(visual.index) * lineHeight)
        CTLineDraw(visual.line, context)
      }
    }
    return RenderedText(
      image: image, minX: 0, maxX: width, isComplete: true, minY: minY, maxY: maxY, isVerticallyComplete: isComplete)
  }

  /// The parts of a range of the line on each visual line drawn, in the row's coordinates.
  private func rects(
    _ range: Range<Int>, visuals: [TypesetLine.VisualLine], line: TypesetLine, minimumWidth: CGFloat = 0
  ) -> [CGRect] {
    visuals.compactMap { visual in
      let lower = max(range.lowerBound, visual.range.lowerBound)
      let upper = min(range.upperBound, visual.range.upperBound)
      // An empty range, such as a match at the end of a line, is on the visual line it starts.
      guard lower < upper || (range.isEmpty && visual.range.contains(range.lowerBound)) else { return nil }
      let start = visual.x + CTLineGetOffsetForStringIndex(visual.line, lower - visual.range.lowerBound, nil)
      let end = visual.x + CTLineGetOffsetForStringIndex(visual.line, upper - visual.range.lowerBound, nil)
      return CGRect(
        x: start, y: CGFloat(visual.index) * metrics.lineHeight, width: max(end - start, minimumWidth),
        height: metrics.lineHeight)
    }
  }

  private func drawWrappedMarks(_ key: TextKey, visuals: [TypesetLine.VisualLine], line: TypesetLine, context: CGContext) {
    let palette = theme.palette
    for mark in key.marks {
      for whole in rects(mark.range, visuals: visuals, line: line, minimumWidth: 2) {
        let rect = whole.insetBy(dx: 0, dy: 1)
        switch mark.style {
        case .addedWord, .removedWord:
          let added = mark.style == .addedWord
          context.setFillColor(theme.cg(added ? palette.addedWordBackground : palette.removedWordBackground))
          context.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
          context.fillPath()
          context.setFillColor(theme.cg(added ? palette.addedMark : palette.removedMark))
          context.fill(CGRect(x: rect.minX, y: rect.maxY - 1.5, width: rect.width, height: 1.5))
        case .match, .currentMatch:
          let path = CGPath(roundedRect: rect.insetBy(dx: -1, dy: 0), cornerWidth: 3, cornerHeight: 3, transform: nil)
          if mark.style == .currentMatch {
            context.setFillColor(theme.cg(palette.matchBackground))
            context.addPath(path)
            context.fillPath()
          }
          context.setStrokeColor(theme.cg(palette.matchOutline))
          context.setLineWidth(mark.style == .currentMatch ? 2 : 1.25)
          context.addPath(path)
          context.strokePath()
        }
      }
    }
  }

  private func drawWrappedSelection(
    _ key: TextKey, visuals: [TypesetLine.VisualLine], line: TypesetLine, width: CGFloat, context: CGContext
  ) {
    guard let range = key.selection else { return }
    context.setFillColor(key.focused ? theme.selection : theme.inactiveSelection)
    for rect in rects(range, visuals: visuals, line: line) {
      let visual = visuals.first { CGFloat($0.index) * metrics.lineHeight == rect.minY }
      // A selection that runs on past this visual line fills to the column's edge.
      let continues = visual.map { range.upperBound > $0.range.upperBound || ($0.range.upperBound == line.length && key.selectionContinues) } ?? false
      context.fill(continues ? CGRect(x: rect.minX, y: rect.minY, width: width - rect.minX, height: rect.height) : rect)
    }
  }

  /// Fills each mark's span with a rounded tint, a point inside the row's top and bottom so marks on
  /// neighbouring rows stay apart, and underlines it.
  ///
  /// Contrast with the syntax colours bounds how far the tint can differ from the line's, and in dark
  /// appearances that is very little. The underline, in the colour of the gutter's `+` or `−`, shows the
  /// change by shape as well as colour.
  private func drawMarks(_ key: TextKey, line: TypesetLine, context: CGContext, minX: CGFloat, maxX: CGFloat) {
    guard !key.marks.isEmpty else { return }
    let palette = theme.palette
    for mark in key.marks {
      let start = line.x(at: mark.range.lowerBound)
      // An empty match, such as at the end of a line, still gets a sliver.
      let end = max(line.x(at: mark.range.upperBound), start + 2)
      guard end > start, end >= minX, start <= maxX else { continue }
      let rect = CGRect(x: start, y: 1, width: end - start, height: max(0, key.height - 2))
      let fill: RGB
      let underline: RGB
      switch mark.style {
      case .addedWord:
        (fill, underline) = (palette.addedWordBackground, palette.addedMark)
      case .removedWord:
        (fill, underline) = (palette.removedWordBackground, palette.removedMark)
      case .match, .currentMatch:
        // Matches are outlined, and the current one is filled too, so they read by shape as well as colour.
        let path = CGPath(roundedRect: rect.insetBy(dx: -1, dy: 0), cornerWidth: 3, cornerHeight: 3, transform: nil)
        if mark.style == .currentMatch {
          context.setFillColor(theme.cg(palette.matchBackground))
          context.addPath(path)
          context.fillPath()
        }
        context.setStrokeColor(theme.cg(palette.matchOutline))
        context.setLineWidth(mark.style == .currentMatch ? 2 : 1.25)
        context.addPath(path)
        context.strokePath()
        continue
      }
      context.setFillColor(theme.cg(fill))
      context.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
      context.fillPath()
      context.setFillColor(theme.cg(underline))
      context.fill(CGRect(x: start, y: rect.maxY - 1.5, width: end - start, height: 1.5))
    }
  }

  private func drawSelection(_ key: TextKey, line: TypesetLine, context: CGContext, maxX: CGFloat) {
    guard let range = key.selection else { return }
    context.setFillColor(key.focused ? theme.selection : theme.inactiveSelection)
    let start = line.x(at: range.lowerBound)
    let end = key.selectionContinues ? maxX : line.x(at: range.upperBound)
    guard end > start else { return }
    context.fill(CGRect(x: start, y: 0, width: end - start, height: key.height))
  }

  /// A width between 12 and 60 characters that varies with the line number but not between draws.
  private func placeholderWidth(_ number: Int) -> CGFloat {
    let hash = UInt32(truncatingIfNeeded: number &* 2_654_435_761) >> 16
    return CGFloat(12 + Int(hash % 48)) * metrics.advance
  }
}

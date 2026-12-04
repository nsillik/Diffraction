import AppKit
import CoreText
import Git
import Highlighting

/// One line of one side, typeset for drawing and for finding the character under the mouse.
///
/// Short lines are one Core Text line. Lines longer than ``TypesetLine/chunkThreshold`` UTF-16 units, such
/// as minified code, are split into chunks of about ``TypesetLine/chunkLength`` units, and a chunk is
/// typeset only when it is drawn or hit-tested. A chunk of printable ASCII is as wide as its length times
/// the font's advance, so its position is known without typesetting it. Other chunks are measured.
final class TypesetLine {
  static let chunkThreshold = 1024
  static let chunkLength = 256

  /// A chunk of the line: its UTF-16 range, and where it sits.
  struct Segment {
    let index: Int
    let range: Range<Int>
    let x: CGFloat
    let width: CGFloat
  }

  /// The length in UTF-16 units.
  let length: Int
  /// The line as it is drawn without wrapping. Made on first use, so a line drawn only wrapped is not typeset
  /// whole too.
  private lazy var whole = makeWhole()
  var segments: [Segment] { whole.segments }
  var width: CGFloat { whole.width }
  private let text: NSString
  private let runs: ArraySlice<StyleRun>
  private let attributes: TextAttributes
  /// The line's visual lines for the wrap last asked for, each typeset when it is first drawn or hit-tested.
  private var wrapped: (wrap: WrappedLine, lines: [CTLine?])?
  /// The UTF-16 units of the visual lines typeset so far, and the cache's total, which they count towards.
  private var visualUnits = 0
  fileprivate var cacheVisualUnits: TypesetCache.VisualUnits?

  init(text: NSString, runs: ArraySlice<StyleRun>, attributes: TextAttributes) {
    self.text = text
    self.runs = runs
    self.attributes = attributes
    length = text.length
  }

  /// A class, so typesetting one segment of a very long line does not copy the others.
  private final class Whole {
    let segments: [Segment]
    /// Each segment's Core Text line, made when it is first drawn or hit-tested.
    var typeset: [CTLine?]
    let width: CGFloat

    init(segments: [Segment], typeset: [CTLine?], width: CGFloat) {
      self.segments = segments
      self.typeset = typeset
      self.width = width
    }
  }

  private func makeWhole() -> Whole {
    if length <= Self.chunkThreshold {
      let line = CTLineCreateWithAttributedString(attributes.string(text, runs: runs, offset: 0))
      let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      return Whole(segments: [Segment(index: 0, range: 0..<length, x: 0, width: width)], typeset: [line], width: width)
    }
    var segments: [Segment] = []
    var typeset: [CTLine?] = []
    var start = 0
    var x: CGFloat = 0
    let buffer = UnsafeMutableBufferPointer<unichar>.allocate(capacity: Self.chunkLength * 2)
    defer { buffer.deallocate() }
    while start < length {
      var end = min(length, start + Self.chunkLength)
      // Never split a composed character, such as a surrogate pair or an emoji sequence.
      if end < length { end = text.rangeOfComposedCharacterSequence(at: end).location }
      if end <= start { end = NSMaxRange(text.rangeOfComposedCharacterSequence(at: start)) }
      text.getCharacters(buffer.baseAddress!, range: NSRange(location: start, length: end - start))
      let isPlainASCII = buffer[0..<(end - start)].allSatisfy { $0 >= 0x20 && $0 < 0x7F }
      if isPlainASCII {
        // Printable ASCII in a monospaced font: the width is known without typesetting.
        segments.append(Segment(index: segments.count, range: start..<end, x: x, width: CGFloat(end - start) * attributes.advance))
        typeset.append(nil)
      } else {
        let line = CTLineCreateWithAttributedString(Self.string(text, runs, attributes, start..<end))
        segments.append(
          Segment(index: segments.count, range: start..<end, x: x, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))))
        typeset.append(line)
      }
      x += segments[segments.count - 1].width
      start = end
    }
    return Whole(segments: segments, typeset: typeset, width: x)
  }

  /// A segment's Core Text line, typeset on first use.
  func line(_ segment: Segment) -> CTLine {
    if let line = whole.typeset[segment.index] { return line }
    let line = CTLineCreateWithAttributedString(Self.string(text, runs, attributes, segment.range))
    whole.typeset[segment.index] = line
    return line
  }

  private static func string(
    _ text: NSString, _ runs: ArraySlice<StyleRun>, _ attributes: TextAttributes, _ range: Range<Int>
  ) -> NSAttributedString {
    attributes.string(
      text.substring(with: NSRange(location: range.lowerBound, length: range.count)) as NSString,
      runs: runs.clipped(to: range), offset: range.lowerBound)
  }

  // MARK: Wrapped

  /// One visual line of a wrapped line: its UTF-16 range, its left edge, and its Core Text line.
  struct VisualLine {
    let index: Int
    let range: Range<Int>
    let x: CGFloat
    let line: CTLine
  }

  /// Visual line `index` of the line wrapped as `wrap`. Continuation lines start after the indent.
  func visualLine(_ index: Int, wrap: WrappedLine) -> VisualLine {
    if wrapped?.wrap != wrap {
      dropVisualLines()
      wrapped = (wrap, Array(repeating: nil, count: wrap.lineCount))
    }
    let range = wrap.range(ofVisualLine: index, length: length)
    let line: CTLine
    if let made = wrapped?.lines[index] {
      line = made
    } else if wrap.lineCount == 1, length <= Self.chunkThreshold {
      // A line that fits is the same Core Text line wrapped or not.
      line = self.line(segments[0])
    } else {
      line = CTLineCreateWithAttributedString(Self.string(text, runs, attributes, range))
      wrapped?.lines[index] = line
      visualUnits += range.count
      cacheVisualUnits?.total += range.count
    }
    return VisualLine(index: index, range: range, x: index == 0 ? 0 : CGFloat(wrap.indent) * attributes.advance, line: line)
  }

  /// Forgets the visual lines, which are typeset again when they are next drawn or hit-tested.
  fileprivate func dropVisualLines() {
    wrapped = nil
    cacheVisualUnits?.total -= visualUnits
    visualUnits = 0
  }

  /// The visual line and x position of a UTF-16 offset in the wrapped line. The end of the line is on its
  /// last visual line.
  func position(at offset: Int, wrap: WrappedLine) -> (line: Int, x: CGFloat) {
    let offset = min(max(0, offset), length)
    let index = min(wrap.visualLine(containing: offset), wrap.lineCount - 1)
    let visual = visualLine(index, wrap: wrap)
    return (index, visual.x + CTLineGetOffsetForStringIndex(visual.line, offset - visual.range.lowerBound, nil))
  }

  /// The UTF-16 offset nearest to an x position on visual line `index`.
  func offset(atX x: CGFloat, visualLine index: Int, wrap: WrappedLine) -> Int {
    let visual = visualLine(min(max(0, index), wrap.lineCount - 1), wrap: wrap)
    guard x > visual.x else { return visual.range.lowerBound }
    let found = CTLineGetStringIndexForPosition(visual.line, CGPoint(x: x - visual.x, y: 0))
    let offset = found == kCFNotFound ? visual.range.upperBound : visual.range.lowerBound + found
    // A position past a continued line's end is its end, not the start of the next visual line.
    return min(offset, visual.range.upperBound)
  }

  /// The segments that overlap a horizontal span, in line coordinates.
  func segments(overlapping minX: CGFloat, _ maxX: CGFloat) -> ArraySlice<Segment> {
    let first = index(atX: minX)
    var end = first
    while end < segments.count, segments[end].x < maxX { end += 1 }
    return segments[first..<max(first, end)]
  }

  /// The x position of a UTF-16 offset, in line coordinates.
  func x(at offset: Int) -> CGFloat {
    let offset = min(max(0, offset), length)
    guard let segment = segments.last(where: { $0.range.lowerBound <= offset }) else { return 0 }
    return segment.x + CTLineGetOffsetForStringIndex(line(segment), offset - segment.range.lowerBound, nil)
  }

  /// The UTF-16 offset nearest to an x position, in line coordinates.
  func offset(atX x: CGFloat) -> Int {
    guard x > 0 else { return 0 }
    guard x < width else { return length }
    let segment = segments[index(atX: x)]
    let index = CTLineGetStringIndexForPosition(line(segment), CGPoint(x: x - segment.x, y: 0))
    return index == kCFNotFound ? segment.range.lowerBound : segment.range.lowerBound + index
  }

  private func index(atX x: CGFloat) -> Int {
    var low = 0
    var high = segments.count - 1
    while low < high {
      let middle = (low + high + 1) / 2
      if segments[middle].x <= x { low = middle } else { high = middle - 1 }
    }
    return max(0, low)
  }
}

/// How text is styled: the fonts, the tab width, and the colour for each highlight style.
struct TextAttributes {
  let advance: CGFloat
  private let regular: [NSAttributedString.Key: Any]
  private let bold: CTFont
  private let italic: CTFont
  private let colors: [HighlightStyle: CGColor]
  private let textColor: CGColor

  private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
  private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
  private static let paragraphKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)

  init(metrics: DiffMetrics, theme: ResolvedTheme) {
    advance = metrics.advance
    bold = metrics.boldFont
    italic = CTFontCreateCopyWithSymbolicTraits(metrics.font, 0, nil, .traitItalic, .traitItalic) ?? metrics.font
    textColor = theme.cg(theme.palette.text)
    var colors: [HighlightStyle: CGColor] = [:]
    for style in HighlightStyle.allCases {
      if let color = theme.palette.color(for: style) { colors[style] = theme.cg(color) }
    }
    self.colors = colors
    // Tabs are four characters wide, measured from the start of the line.
    var interval = metrics.advance * 4
    let paragraph = withUnsafeBytes(of: &interval) { bytes in
      var settings = [
        CTParagraphStyleSetting(
          spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size, value: bytes.baseAddress!)
      ]
      let empty: CFArray = [] as CFArray
      return withUnsafeBytes(of: empty) { tabStops in
        settings.append(
          CTParagraphStyleSetting(spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: tabStops.baseAddress!))
        return CTParagraphStyleCreate(settings, settings.count)
      }
    }
    regular = [Self.fontKey: metrics.font, Self.colorKey: textColor, Self.paragraphKey: paragraph]
  }

  /// Styles part of a line. `offset` is where `text` starts within the line, which the runs are relative to.
  func string(_ text: NSString, runs: some Collection<StyleRun>, offset: Int) -> NSAttributedString {
    let string = NSMutableAttributedString(string: text as String, attributes: regular)
    let length = text.length
    for run in runs {
      let start = max(0, Int(run.start) - offset)
      let end = min(length, Int(run.end) - offset)
      guard end > start else { continue }
      let range = NSRange(location: start, length: end - start)
      if let color = colors[run.style] { string.addAttribute(Self.colorKey, value: color, range: range) }
      // Colour never carries meaning alone, so the theme's bold and italic styles change the font too.
      if HighlightTheme.isBold(run.style) {
        string.addAttribute(Self.fontKey, value: bold, range: range)
      } else if HighlightTheme.isItalic(run.style) {
        string.addAttribute(Self.fontKey, value: italic, range: range)
      }
    }
    return string
  }
}

extension ArraySlice<StyleRun> {
  /// The runs that overlap a UTF-16 range. Runs are sorted and do not overlap.
  func clipped(to range: Range<Int>) -> ArraySlice<StyleRun> {
    var low = startIndex
    var high = endIndex
    while low < high {
      let middle = (low + high) / 2
      if Int(self[middle].end) <= range.lowerBound { low = middle + 1 } else { high = middle }
    }
    var end = low
    while end < endIndex, Int(self[end].start) < range.upperBound { end += 1 }
    return self[low..<end]
  }
}

/// Typeset lines by content, line, and whether they were coloured, so scrolling back does not typeset
/// again and hit-testing reuses what drawing made.
///
/// It holds at most `limit` lines and `unitLimit` UTF-16 units of text in all, because a file of very long
/// lines would otherwise keep hundreds of megabytes of text and typesetting.
///
/// A wrapped line also keeps a Core Text line for each visual line drawn. That takes about 90 bytes a
/// UTF-16 unit, against 2 for the text, so those units have a limit of their own, `visualUnitLimit`. Past it
/// every line drops its visual lines and keeps its text.
final class TypesetCache {
  /// The UTF-16 units typeset as visual lines by the lines in the cache, which add to it as they are drawn.
  fileprivate final class VisualUnits {
    var total = 0
  }

  struct Key: Hashable {
    var blob: ObjectID
    var line: Int
    var highlighted: Bool
  }

  private var lines: [Key: TypesetLine] = [:]
  private var units = 0
  private let limit: Int
  private let unitLimit: Int
  private var visualUnits = VisualUnits()
  private let visualUnitLimit: Int

  init(limit: Int = 3_000, unitLimit: Int = 8_000_000, visualUnitLimit: Int = 500_000) {
    self.limit = limit
    self.unitLimit = unitLimit
    self.visualUnitLimit = visualUnitLimit
  }

  func line(_ key: Key, make: () -> TypesetLine) -> TypesetLine {
    // Checked on every use, because lines already in the cache typeset more as they are scrolled through.
    if visualUnits.total > visualUnitLimit {
      for line in lines.values { line.dropVisualLines() }
    }
    if let line = lines[key] { return line }
    let line = make()
    // The rows on screen need far less than the limits, so dropping everything costs one retypeset.
    if lines.count >= limit || units + line.length > unitLimit { removeAll() }
    lines[key] = line
    line.cacheVisualUnits = visualUnits
    units += line.length
    return line
  }

  func removeAll() {
    lines.removeAll(keepingCapacity: true)
    units = 0
    // A line still in use elsewhere keeps counting towards the old total.
    visualUnits = VisualUnits()
  }

  /// The cached lines and their total length in UTF-16 units, for measurements.
  var size: (lines: Int, units: Int) { (lines.count, units) }

  /// The UTF-16 units typeset as visual lines of wrapped lines, for measurements.
  var typesetVisualUnits: Int { visualUnits.total }
}

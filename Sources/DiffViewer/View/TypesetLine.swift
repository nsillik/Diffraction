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

  final class Segment {
    let range: Range<Int>
    let x: CGFloat
    let width: CGFloat
    private let string: NSAttributedString
    private var typeset: CTLine?

    init(range: Range<Int>, x: CGFloat, width: CGFloat, string: NSAttributedString, line: CTLine?) {
      self.range = range
      self.x = x
      self.width = width
      self.string = string
      self.typeset = line
    }

    var line: CTLine {
      if let typeset { return typeset }
      let line = CTLineCreateWithAttributedString(string)
      typeset = line
      return line
    }
  }

  let segments: [Segment]
  /// The length in UTF-16 units.
  let length: Int
  let width: CGFloat

  init(text: NSString, runs: ArraySlice<StyleRun>, attributes: TextAttributes) {
    length = text.length
    if length <= Self.chunkThreshold {
      let string = attributes.string(text, runs: runs, offset: 0)
      let line = CTLineCreateWithAttributedString(string)
      let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      segments = [Segment(range: 0..<length, x: 0, width: width, string: string, line: line)]
      self.width = width
      return
    }
    var segments: [Segment] = []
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
      let string = attributes.string(
        text.substring(with: NSRange(location: start, length: end - start)) as NSString,
        runs: runs.clipped(to: start..<end), offset: start)
      let segment: Segment
      if isPlainASCII {
        let width = CGFloat(end - start) * attributes.advance
        segment = Segment(range: start..<end, x: x, width: width, string: string, line: nil)
      } else {
        let line = CTLineCreateWithAttributedString(string)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        segment = Segment(range: start..<end, x: x, width: width, string: string, line: line)
      }
      segments.append(segment)
      x += segment.width
      start = end
    }
    self.segments = segments
    width = x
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
    return segment.x + CTLineGetOffsetForStringIndex(segment.line, offset - segment.range.lowerBound, nil)
  }

  /// The UTF-16 offset nearest to an x position, in line coordinates.
  func offset(atX x: CGFloat) -> Int {
    guard x > 0 else { return 0 }
    guard x < width else { return length }
    let segment = segments[index(atX: x)]
    let index = CTLineGetStringIndexForPosition(segment.line, CGPoint(x: x - segment.x, y: 0))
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
  private let colors: [HighlightStyle: CGColor]
  private let textColor: CGColor

  private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
  private static let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
  private static let paragraphKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)

  init(metrics: DiffMetrics, theme: ResolvedTheme) {
    advance = metrics.advance
    bold = metrics.boldFont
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
      if run.style == .heading || run.style == .strong { string.addAttribute(Self.fontKey, value: bold, range: range) }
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
final class TypesetCache {
  struct Key: Hashable {
    var blob: ObjectID
    var line: Int
    var highlighted: Bool
  }

  private var lines: [Key: TypesetLine] = [:]
  private let limit: Int

  init(limit: Int = 3_000) {
    self.limit = limit
  }

  func line(_ key: Key, make: () -> TypesetLine) -> TypesetLine {
    if let line = lines[key] { return line }
    let line = make()
    // Visible rows are a few hundred at most, so dropping everything at the limit costs one retypeset.
    if lines.count >= limit { lines.removeAll(keepingCapacity: true) }
    lines[key] = line
    return line
  }

  func removeAll() { lines.removeAll() }
}

import AppKit
import CoreText
import Git

/// Fonts and fixed sizes for the diff, and the horizontal layout of the two sides.
struct DiffMetrics {
  let font: CTFont
  let boldFont: CTFont
  let gutterFont: CTFont
  let ascent: CGFloat
  let descent: CGFloat
  /// The width of one character of the text font. The font is monospaced, so this places ASCII exactly.
  let advance: CGFloat
  let gutterAdvance: CGFloat
  let rows: RowMetrics
  /// Space between the gutter and the text, and after the end of the text.
  let textInset: CGFloat = 8
  let markWidth: CGFloat = 16
  let numberPadding: CGFloat = 8
  let separatorWidth: CGFloat = 1

  init(fontSize: CGFloat = 12) {
    let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) as CTFont
    self.font = font
    boldFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold) as CTFont
    gutterFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize - 1, weight: .regular) as CTFont
    ascent = CTFontGetAscent(font)
    descent = CTFontGetDescent(font)
    advance = Self.advance(of: "0", in: font)
    gutterAdvance = Self.advance(of: "0", in: gutterFont)
    let lineHeight = ceil(ascent + descent + CTFontGetLeading(font)) + 5
    rows = RowMetrics(
      lineHeight: lineHeight, headerHeight: 34, collapsedHeight: lineHeight + 8, noticeHeight: lineHeight * 2 + 8)
  }

  var lineHeight: CGFloat { rows.lineHeight }

  /// The baseline of a single line of text in a row of the given height.
  func baseline(inRowOfHeight height: CGFloat) -> CGFloat {
    floor((height - (ascent + descent)) / 2 + ascent)
  }

  private static func advance(of character: String, in font: CTFont) -> CGFloat {
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: character, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
    return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
  }
}

/// Where each side's gutter and text sit across the width of the view.
///
/// Unified, there is one column across the whole width, whichever side a row shows, and its gutter has a
/// number column for each side, old first.
struct ColumnLayout: Equatable {
  /// The width of the line-number column, sized for the document's largest line number.
  let numberWidth: CGFloat
  let markWidth: CGFloat
  let width: CGFloat
  let separatorWidth: CGFloat
  let unified: Bool

  init(width: CGFloat, largestLineNumber: Int, metrics: DiffMetrics, unified: Bool = false) {
    let digits = max(3, String(max(1, largestLineNumber)).count)
    numberWidth = ceil(CGFloat(digits) * metrics.gutterAdvance + metrics.numberPadding * 2)
    markWidth = metrics.markWidth
    self.width = width
    separatorWidth = metrics.separatorWidth
    self.unified = unified
  }

  /// The line numbers and the change mark: one number side by side, both unified.
  var gutterWidth: CGFloat { numberWidth * (unified ? 2 : 1) + markWidth }
  /// Where the change mark starts within the gutter.
  var markX: CGFloat { gutterWidth - markWidth }
  var leftWidth: CGFloat { floor((width - separatorWidth) / 2) }

  /// The whole column of one side, gutter included. Unified, both sides share the whole width.
  func side(_ side: DiffSide) -> CGRect {
    if unified { return CGRect(x: 0, y: 0, width: width, height: 0) }
    switch side {
    case .old: return CGRect(x: 0, y: 0, width: leftWidth, height: 0)
    case .new:
      return CGRect(x: leftWidth + separatorWidth, y: 0, width: max(0, width - leftWidth - separatorWidth), height: 0)
    }
  }

  /// The text part of a side, right of its gutter.
  func text(_ side: DiffSide) -> CGRect {
    let column = self.side(side)
    return CGRect(x: column.minX + gutterWidth, y: 0, width: max(0, column.width - gutterWidth), height: 0)
  }

  var separatorX: CGFloat { leftWidth }

  /// The side under an x position. Unified, only the gutter's number columns tell the sides apart, and
  /// text belongs to the new side.
  func side(at x: CGFloat) -> DiffSide {
    if unified { return x < numberWidth ? .old : .new }
    return x < leftWidth + separatorWidth / 2 ? .old : .new
  }
}

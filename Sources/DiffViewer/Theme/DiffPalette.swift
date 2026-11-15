import AppKit
import Highlighting

/// An sRGB colour with 8 bits per channel.
nonisolated struct RGB: Hashable, Sendable {
  var red: UInt8
  var green: UInt8
  var blue: UInt8

  init(_ hex: UInt32) {
    red = UInt8((hex >> 16) & 0xFF)
    green = UInt8((hex >> 8) & 0xFF)
    blue = UInt8(hex & 0xFF)
  }

  var cgColor: CGColor {
    CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
  }

  var nsColor: NSColor {
    NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
  }

  /// Relative luminance, as WCAG 2 defines it.
  var luminance: Double {
    func channel(_ value: UInt8) -> Double {
      let value = Double(value) / 255
      return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
  }

  /// The WCAG 2 contrast ratio between two colours, from 1 to 21.
  func contrast(with other: RGB) -> Double {
    let (lighter, darker) = luminance > other.luminance ? (luminance, other.luminance) : (other.luminance, luminance)
    return (lighter + 0.05) / (darker + 0.05)
  }
}

/// The diff's colours for one appearance.
///
/// There are four: light, dark, and their increased-contrast variants. Text and line numbers reach a
/// contrast of at least 4.5:1 on every background they are drawn on, and 7:1 with increased contrast.
/// The tests check this. Selection and the cursor follow the system accent colour instead.
nonisolated struct DiffPalette: Hashable, Sendable {
  var background: RGB
  var text: RGB
  /// Line numbers, collapsed-row labels, and notices.
  var secondaryText: RGB
  var addedBackground: RGB
  var addedGutter: RGB
  var addedMark: RGB
  var removedBackground: RGB
  var removedGutter: RGB
  var removedMark: RGB
  var filler: RGB
  var fillerStripe: RGB
  var collapsedBackground: RGB
  var headerBackground: RGB
  var separator: RGB
  var placeholder: RGB
  var syntax: Syntax

  /// Colours for highlight styles. Styles without their own colour use the text colour.
  struct Syntax: Hashable, Sendable {
    var comment: RGB
    var keyword: RGB
    var string: RGB
    var escape: RGB
    var number: RGB
    var constant: RGB
    var type: RGB
    var builtinType: RGB
    var function: RGB
    var property: RGB
    var attribute: RGB
    var tag: RGB
    var label: RGB
    var namespace: RGB
    var variableBuiltin: RGB
    var heading: RGB
    var link: RGB
    var inserted: RGB
    var deleted: RGB
    var error: RGB

    var all: [RGB] {
      [
        comment, keyword, string, escape, number, constant, type, builtinType, function, property, attribute, tag,
        label, namespace, variableBuiltin, heading, link, inserted, deleted, error,
      ]
    }
  }

  /// The colour for a style, or nil for the text colour.
  func color(for style: HighlightStyle) -> RGB? {
    switch style {
    case .none, .plain, .operator, .punctuation, .variable, .parameter, .embedded, .emphasis, .strong: nil
    case .comment, .quote, .raw: syntax.comment
    case .keyword, .listMarker: syntax.keyword
    case .string: syntax.string
    case .stringEscape, .stringSpecial: syntax.escape
    case .number: syntax.number
    case .constant, .constantBuiltin: syntax.constant
    case .function, .functionBuiltin, .constructor: syntax.function
    case .type: syntax.type
    case .typeBuiltin: syntax.builtinType
    case .variableBuiltin: syntax.variableBuiltin
    case .property: syntax.property
    case .attribute: syntax.attribute
    case .tag: syntax.tag
    case .label: syntax.label
    case .namespace: syntax.namespace
    case .heading: syntax.heading
    case .link: syntax.link
    case .inserted: syntax.inserted
    case .deleted: syntax.deleted
    case .error: syntax.error
    }
  }

  /// The palette for an appearance.
  ///
  /// High-contrast appearances cannot be created by name; AppKit derives them from the system's Increase
  /// Contrast setting. That setting is passed in as well, so either signal selects the high-contrast palette.
  static func `for`(_ appearance: NSAppearance, increaseContrast: Bool) -> DiffPalette {
    let match = appearance.bestMatch(from: [
      .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
    ])
    switch match {
    case .accessibilityHighContrastAqua: return .lightHighContrast
    case .accessibilityHighContrastDarkAqua: return .darkHighContrast
    case .darkAqua: return increaseContrast ? .darkHighContrast : .dark
    default: return increaseContrast ? .lightHighContrast : .light
    }
  }

  static let light = DiffPalette(
    background: RGB(0xFFFFFF), text: RGB(0x1F2328), secondaryText: RGB(0x57606A),
    addedBackground: RGB(0xE6FFEC), addedGutter: RGB(0xCCFFD8), addedMark: RGB(0x116329),
    removedBackground: RGB(0xFFEBE9), removedGutter: RGB(0xFFD7D5), removedMark: RGB(0xA40E26),
    filler: RGB(0xF6F8FA), fillerStripe: RGB(0xE4E8ED), collapsedBackground: RGB(0xEEF3FA),
    headerBackground: RGB(0xF6F8FA), separator: RGB(0xD0D7DE), placeholder: RGB(0xE6E9ED),
    syntax: Syntax(
      comment: RGB(0x5A6672), keyword: RGB(0x9B2393), string: RGB(0xB0261C), escape: RGB(0x9B2393),
      number: RGB(0x1C00CF), constant: RGB(0x6C36A9), type: RGB(0x0B4F79), builtinType: RGB(0x6C36A9),
      function: RGB(0x2F6871), property: RGB(0x2F6871), attribute: RGB(0x7A5A00), tag: RGB(0x0B4F79),
      label: RGB(0x7A5A00), namespace: RGB(0x0B4F79), variableBuiltin: RGB(0x9B2393), heading: RGB(0x0B4F79),
      link: RGB(0x0E58B7), inserted: RGB(0x116329), deleted: RGB(0xA40E26), error: RGB(0xA40E26)))

  static let dark = DiffPalette(
    background: RGB(0x1E1E1E), text: RGB(0xE6E6E6), secondaryText: RGB(0xA8A8AE),
    addedBackground: RGB(0x1F3627), addedGutter: RGB(0x22402A), addedMark: RGB(0x56D364),
    removedBackground: RGB(0x3D2426), removedGutter: RGB(0x4A282B), removedMark: RGB(0xFF7B72),
    filler: RGB(0x262628), fillerStripe: RGB(0x313134), collapsedBackground: RGB(0x1F2632),
    headerBackground: RGB(0x28282B), separator: RGB(0x3A3A3E), placeholder: RGB(0x343438),
    syntax: Syntax(
      comment: RGB(0x8C9AA6), keyword: RGB(0xFF7AB2), string: RGB(0xFF8E7F), escape: RGB(0xFF7AB2),
      number: RGB(0xD9C97C), constant: RGB(0xD0A8FF), type: RGB(0x6BDCFF), builtinType: RGB(0xD0A8FF),
      function: RGB(0x7CC7B5), property: RGB(0x7CC7B5), attribute: RGB(0xE0A877), tag: RGB(0x6BDCFF),
      label: RGB(0xE0A877), namespace: RGB(0x6BDCFF), variableBuiltin: RGB(0xFF7AB2), heading: RGB(0x6BDCFF),
      link: RGB(0x78B4FF), inserted: RGB(0x56D364), deleted: RGB(0xFF7B72), error: RGB(0xFF7B72)))

  static let lightHighContrast = DiffPalette(
    background: RGB(0xFFFFFF), text: RGB(0x000000), secondaryText: RGB(0x30363D),
    addedBackground: RGB(0xD8F6DF), addedGutter: RGB(0xA9E8B8), addedMark: RGB(0x0A4A1C),
    removedBackground: RGB(0xFFE0DC), removedGutter: RGB(0xFFBDB5), removedMark: RGB(0x6E0817),
    filler: RGB(0xEDEFF2), fillerStripe: RGB(0xBFC5CC), collapsedBackground: RGB(0xE2EBF7),
    headerBackground: RGB(0xEDEFF2), separator: RGB(0x6E7781), placeholder: RGB(0xD5D9DE),
    syntax: Syntax(
      comment: RGB(0x3B444D), keyword: RGB(0x6A0D63), string: RGB(0x7F160F), escape: RGB(0x6A0D63),
      number: RGB(0x14009A), constant: RGB(0x4C2180), type: RGB(0x063A5A), builtinType: RGB(0x4C2180),
      function: RGB(0x1E4A50), property: RGB(0x1E4A50), attribute: RGB(0x553F00), tag: RGB(0x063A5A),
      label: RGB(0x553F00), namespace: RGB(0x063A5A), variableBuiltin: RGB(0x6A0D63), heading: RGB(0x063A5A),
      link: RGB(0x0A3F85), inserted: RGB(0x0A4A1C), deleted: RGB(0x6E0817), error: RGB(0x6E0817)))

  static let darkHighContrast = DiffPalette(
    background: RGB(0x000000), text: RGB(0xFFFFFF), secondaryText: RGB(0xD8D8DC),
    addedBackground: RGB(0x0B2A14), addedGutter: RGB(0x124222), addedMark: RGB(0x9EF0A4),
    removedBackground: RGB(0x36101A), removedGutter: RGB(0x521824), removedMark: RGB(0xFFB8B0),
    filler: RGB(0x161618), fillerStripe: RGB(0x3A3A40), collapsedBackground: RGB(0x111A28),
    headerBackground: RGB(0x1C1C1F), separator: RGB(0x8B8B93), placeholder: RGB(0x2C2C31),
    syntax: Syntax(
      comment: RGB(0xB4BEC8), keyword: RGB(0xFFA3CC), string: RGB(0xFFB3A8), escape: RGB(0xFFA3CC),
      number: RGB(0xEDE2A6), constant: RGB(0xE2CCFF), type: RGB(0x9EE8FF), builtinType: RGB(0xE2CCFF),
      function: RGB(0xA5E0D2), property: RGB(0xA5E0D2), attribute: RGB(0xF2C9A0), tag: RGB(0x9EE8FF),
      label: RGB(0xF2C9A0), namespace: RGB(0x9EE8FF), variableBuiltin: RGB(0xFFA3CC), heading: RGB(0x9EE8FF),
      link: RGB(0xA8CEFF), inserted: RGB(0x9EF0A4), deleted: RGB(0xFFB8B0), error: RGB(0xFFB8B0)))

  static let all: [(name: String, palette: DiffPalette, minimumContrast: Double)] = [
    ("light", .light, 4.5), ("dark", .dark, 4.5),
    ("light, increased contrast", .lightHighContrast, 7), ("dark, increased contrast", .darkHighContrast, 7),
  ]
}

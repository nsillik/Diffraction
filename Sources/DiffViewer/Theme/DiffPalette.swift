import AppKit
import Highlighting

/// An sRGB colour with 8 bits per channel.
nonisolated struct RGB: Hashable, Sendable {
  var red: UInt8
  var green: UInt8
  var blue: UInt8

  init(_ color: SRGBColor) {
    red = color.red
    green = color.green
    blue = color.blue
  }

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
/// There are four: light, dark, and their increased-contrast variants. Text, syntax colours, and the
/// line backgrounds come from the highlighter's theme, ``HighlightTheme/standard``, which checks every
/// syntax colour against those backgrounds. This palette adds the diff's own colours: gutters, marks,
/// filler, collapsed rows, and headers. Line numbers reach 4.5:1 on every background they are drawn on,
/// and 7:1 with increased contrast; the tests check this. Selection and the cursor follow the system
/// accent colour instead.
nonisolated struct DiffPalette: Hashable, Sendable {
  let appearance: HighlightTheme.Appearance
  /// The highlighter's colours for this appearance.
  let highlight: HighlightTheme.Palette
  var secondaryText: RGB
  var addedGutter: RGB
  var addedMark: RGB
  var removedGutter: RGB
  var removedMark: RGB
  var filler: RGB
  var fillerStripe: RGB
  var collapsedBackground: RGB
  var headerBackground: RGB
  var separator: RGB
  var placeholder: RGB
  /// Around every search match, so a match shows by shape as well as colour.
  var matchOutline: RGB

  var background: RGB { RGB(highlight.background) }
  var text: RGB { RGB(highlight.text) }
  var addedBackground: RGB { RGB(highlight.insertedBackground) }
  var removedBackground: RGB { RGB(highlight.deletedBackground) }
  /// Behind the words that changed within a changed line.
  var addedWordBackground: RGB { RGB(highlight.insertedWordBackground) }
  var removedWordBackground: RGB { RGB(highlight.deletedWordBackground) }
  /// Behind the current search match.
  var matchBackground: RGB { RGB(highlight.matchBackground) }

  static func == (lhs: DiffPalette, rhs: DiffPalette) -> Bool { lhs.appearance == rhs.appearance }
  func hash(into hasher: inout Hasher) { hasher.combine(appearance) }

  /// The colour for a style, or nil for the text colour.
  func color(for style: HighlightStyle) -> RGB? {
    let color = highlight.color(for: style)
    return color == highlight.text ? nil : RGB(color)
  }

  /// Every colour a style can have, for resolving them once.
  var syntaxColors: [RGB] { HighlightStyle.allCases.compactMap(color(for:)) }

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

  private init(
    _ appearance: HighlightTheme.Appearance, secondaryText: UInt32, addedGutter: UInt32, addedMark: UInt32,
    removedGutter: UInt32, removedMark: UInt32, filler: UInt32, fillerStripe: UInt32, collapsedBackground: UInt32,
    headerBackground: UInt32, separator: UInt32, placeholder: UInt32, matchOutline: UInt32
  ) {
    self.appearance = appearance
    highlight = HighlightTheme.standard.palette(for: appearance)
    self.secondaryText = RGB(secondaryText)
    self.addedGutter = RGB(addedGutter)
    self.addedMark = RGB(addedMark)
    self.removedGutter = RGB(removedGutter)
    self.removedMark = RGB(removedMark)
    self.filler = RGB(filler)
    self.fillerStripe = RGB(fillerStripe)
    self.collapsedBackground = RGB(collapsedBackground)
    self.headerBackground = RGB(headerBackground)
    self.separator = RGB(separator)
    self.placeholder = RGB(placeholder)
    self.matchOutline = RGB(matchOutline)
  }

  static let light = DiffPalette(
    .light, secondaryText: 0x57606A, addedGutter: 0xCCFFD8, addedMark: 0x116329, removedGutter: 0xFFD7D5,
    removedMark: 0xA40E26, filler: 0xF6F8FA, fillerStripe: 0xE4E8ED, collapsedBackground: 0xEEF3FA,
    headerBackground: 0xF6F8FA, separator: 0xD0D7DE, placeholder: 0xE6E9ED, matchOutline: 0x9A6700)

  static let dark = DiffPalette(
    .dark, secondaryText: 0xA8A8AE, addedGutter: 0x22402A, addedMark: 0x56D364, removedGutter: 0x4A282B,
    removedMark: 0xFF7B72, filler: 0x262628, fillerStripe: 0x313134, collapsedBackground: 0x1F2632,
    headerBackground: 0x28282B, separator: 0x3A3A3E, placeholder: 0x343438, matchOutline: 0xE3B341)

  static let lightHighContrast = DiffPalette(
    .lightIncreasedContrast, secondaryText: 0x30363D, addedGutter: 0xA9E8B8, addedMark: 0x0A4A1C,
    removedGutter: 0xFFBDB5, removedMark: 0x6E0817, filler: 0xEDEFF2, fillerStripe: 0xBFC5CC,
    collapsedBackground: 0xE2EBF7, headerBackground: 0xEDEFF2, separator: 0x6E7781, placeholder: 0xD5D9DE,
    matchOutline: 0x7A5200)

  static let darkHighContrast = DiffPalette(
    .darkIncreasedContrast, secondaryText: 0xD8D8DC, addedGutter: 0x124222, addedMark: 0x9EF0A4,
    removedGutter: 0x521824, removedMark: 0xFFB8B0, filler: 0x161618, fillerStripe: 0x3A3A40,
    collapsedBackground: 0x111A28, headerBackground: 0x28282B, separator: 0x8B8B93, placeholder: 0x2C2C31,
    matchOutline: 0xF2CC60)

  static let all: [(name: String, palette: DiffPalette, minimumContrast: Double)] = [
    ("light", .light, 4.5), ("dark", .dark, 4.5),
    ("light, increased contrast", .lightHighContrast, 7), ("dark, increased contrast", .darkHighContrast, 7),
  ]
}

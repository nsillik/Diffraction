import CoreGraphics
import Foundation

/// An sRGB colour with 8 bits per channel.
public struct SRGBColor: Hashable, Sendable, CustomStringConvertible {
  public var red: UInt8
  public var green: UInt8
  public var blue: UInt8

  /// A colour from `0xRRGGBB`.
  public init(_ hex: UInt32) {
    red = UInt8((hex >> 16) & 0xFF)
    green = UInt8((hex >> 8) & 0xFF)
    blue = UInt8(hex & 0xFF)
  }

  public var cgColor: CGColor {
    CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
  }

  /// Relative luminance, as WCAG 2 defines it.
  public var relativeLuminance: Double {
    func linear(_ channel: UInt8) -> Double {
      let value = Double(channel) / 255
      return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  /// The WCAG 2 contrast ratio between two colours, from 1 to 21.
  public func contrastRatio(with other: SRGBColor) -> Double {
    let (lighter, darker) = (max(relativeLuminance, other.relativeLuminance), min(relativeLuminance, other.relativeLuminance))
    return (lighter + 0.05) / (darker + 0.05)
  }

  public var description: String { String(format: "#%02X%02X%02X", red, green, blue) }
}

/// The syntax colours for each appearance.
///
/// Colours are kept in a small table keyed by ``HighlightStyle``, never by capture name. The view resolves a
/// palette once per appearance change into ``Palette/cgColors``, indexed by the style's raw value, so drawing
/// a row does no lookups by name.
public struct HighlightTheme: Sendable {
  public enum Appearance: CaseIterable, Hashable, Sendable {
    case light
    case dark
    /// Light with the Increase Contrast accessibility setting.
    case lightIncreasedContrast
    /// Dark with the Increase Contrast accessibility setting.
    case darkIncreasedContrast

    public var increasesContrast: Bool { self == .lightIncreasedContrast || self == .darkIncreasedContrast }

    /// The contrast every colour must reach against every background: WCAG AA for normal text, and AAA
    /// with Increase Contrast.
    public var minimumContrast: Double { increasesContrast ? 7 : 4.5 }
  }

  /// One appearance's colours.
  public struct Palette: Sendable {
    /// Uncoloured text, and every style without its own colour.
    public var text: SRGBColor
    /// The text background, which matches `NSColor.textBackgroundColor`.
    public var background: SRGBColor
    /// Backgrounds of added and removed lines. Every colour is checked against these too, so the diff view
    /// must keep its line tints at least this light (light appearances) or this dark (dark appearances).
    public var insertedBackground: SRGBColor
    public var deletedBackground: SRGBColor
    /// Backgrounds of the words that changed within a changed line. Every colour is checked against these
    /// too. They are as light (or as dark) as contrast allows, and more saturated than the line's tint.
    public var insertedWordBackground: SRGBColor
    public var deletedWordBackground: SRGBColor
    /// Behind the current search match. Every colour is checked against it too.
    public var matchBackground: SRGBColor
    public var styles: [HighlightStyle: SRGBColor]

    /// The colour for a style. Styles without their own colour use the text colour.
    public func color(for style: HighlightStyle) -> SRGBColor {
      styles[style] ?? text
    }

    /// Every style's colour, indexed by `HighlightStyle.rawValue`.
    public var cgColors: [CGColor] {
      HighlightStyle.allCases.map { color(for: $0).cgColor }
    }

    public var backgrounds: [SRGBColor] {
      [background, insertedBackground, deletedBackground, insertedWordBackground, deletedWordBackground, matchBackground]
    }
  }

  public var name: String
  public var palettes: [Appearance: Palette]

  public func palette(for appearance: Appearance) -> Palette {
    palettes[appearance]!
  }

  /// Bold styles, for the view's font choice. Colour never carries meaning alone, so headings and strong
  /// text are also bold, and emphasis is italic.
  public static func isBold(_ style: HighlightStyle) -> Bool { style == .heading || style == .strong }
  public static func isItalic(_ style: HighlightStyle) -> Bool { style == .emphasis }
}

extension HighlightTheme {
  /// The first theme, in the spirit of Xcode's default colours. Each colour was adjusted only as far as
  /// needed to reach 4.55:1 against every background, word backgrounds included, or 7.05:1 with Increase
  /// Contrast, a little above the WCAG targets. `HighlightThemeTests` checks every ratio.
  public static let standard = HighlightTheme(
    name: "Standard",
    palettes: [
      .light: Palette(
        text: SRGBColor(0x1D1D1F), background: SRGBColor(0xFFFFFF),
        insertedBackground: SRGBColor(0xE6FFEC), deletedBackground: SRGBColor(0xFFEBE9),
        insertedWordBackground: SRGBColor(0xBDFAC6), deletedWordBackground: SRGBColor(0xFFD9D5),
        matchBackground: SRGBColor(0xFFEE8A),
        styles: styles(
          comment: 0x576571, keyword: 0x9B2393, string: 0xC41A16, stringEscape: 0x1C00CF, stringSpecial: 0xA0450B,
          number: 0x1C00CF, constant: 0x326C73, function: 0x326C73, functionBuiltin: 0x6C36A9, type: 0x0B4F79,
          attribute: 0x805E03, label: 0x643820, link: 0x0E0EFF, inserted: 0x187332, deleted: 0xC2202B,
          error: 0xBE2A19)),
      .dark: Palette(
        text: SRGBColor(0xDFDFE0), background: SRGBColor(0x1E1E1E),
        insertedBackground: SRGBColor(0x203224), deletedBackground: SRGBColor(0x342322),
        insertedWordBackground: SRGBColor(0x0E3F19), deletedWordBackground: SRGBColor(0x5E1219),
        matchBackground: SRGBColor(0x3D3300),
        styles: styles(
          comment: 0x95A1AC, keyword: 0xFF7AB2, string: 0xFF8170, stringEscape: 0xD9C97C, stringSpecial: 0xFFA14F,
          number: 0xD9C97C, constant: 0x67B7A4, function: 0x67B7A4, functionBuiltin: 0xB88BED, type: 0x5DD8FF,
          attribute: 0xCC9768, label: 0xFFA14F, link: 0x6D9EFF, inserted: 0x7BD88F, deleted: 0xFF7373,
          error: 0xFF7373, typeBuiltin: 0xDABAFF)),
      .lightIncreasedContrast: Palette(
        text: SRGBColor(0x000000), background: SRGBColor(0xFFFFFF),
        insertedBackground: SRGBColor(0xE6FFEC), deletedBackground: SRGBColor(0xFFEBE9),
        insertedWordBackground: SRGBColor(0xC4FBCC), deletedWordBackground: SRGBColor(0xFFDFDC),
        matchBackground: SRGBColor(0xFFF3A8),
        styles: styles(
          comment: 0x3E4C58, keyword: 0x801F78, string: 0x931815, stringEscape: 0x1C00CF, stringSpecial: 0x7D340A,
          number: 0x1C00CF, constant: 0x245057, function: 0x245057, functionBuiltin: 0x622F98, type: 0x0B4E78,
          attribute: 0x654403, label: 0x643820, link: 0x0D0DF4, inserted: 0x155523, deleted: 0x8E2022,
          error: 0x8E2119)),
      .darkIncreasedContrast: Palette(
        text: SRGBColor(0xFFFFFF), background: SRGBColor(0x1E1E1E),
        insertedBackground: SRGBColor(0x203224), deletedBackground: SRGBColor(0x342322),
        insertedWordBackground: SRGBColor(0x0C3A16), deletedWordBackground: SRGBColor(0x58101A),
        matchBackground: SRGBColor(0x332A00),
        styles: styles(
          comment: 0xB7C2CD, keyword: 0xFFA6CB, string: 0xFFAAA9, stringEscape: 0xD9C97C, stringSpecial: 0xFFAE6E,
          number: 0xD9C97C, constant: 0x91CCBA, function: 0x91CCBA, functionBuiltin: 0xCEB6ED, type: 0x5DD8FF,
          attribute: 0xE5B79E, label: 0xFFAE6E, link: 0xA1C1FF, inserted: 0x7BD88F, deleted: 0xFFAAAA,
          error: 0xFFAAAA, typeBuiltin: 0xDABAFF)),
    ]
  )

  /// Spreads a few base colours over every style, so related styles stay consistent: keywords, built-in
  /// constants, `self`, tags, and list markers share a colour, as do types, namespaces, and constructors.
  private static func styles(
    comment: UInt32, keyword: UInt32, string: UInt32, stringEscape: UInt32, stringSpecial: UInt32,
    number: UInt32, constant: UInt32, function: UInt32, functionBuiltin: UInt32, type: UInt32,
    attribute: UInt32, label: UInt32, link: UInt32, inserted: UInt32, deleted: UInt32, error: UInt32,
    typeBuiltin: UInt32? = nil
  ) -> [HighlightStyle: SRGBColor] {
    let pairs: [(HighlightStyle, UInt32)] = [
      (.comment, comment), (.quote, comment),
      (.keyword, keyword), (.constantBuiltin, keyword), (.variableBuiltin, keyword), (.tag, keyword),
      (.listMarker, keyword),
      (.string, string), (.stringEscape, stringEscape), (.stringSpecial, stringSpecial),
      (.number, number),
      (.constant, constant), (.function, function), (.property, constant),
      (.functionBuiltin, functionBuiltin), (.typeBuiltin, typeBuiltin ?? functionBuiltin),
      (.type, type), (.namespace, type), (.constructor, type), (.heading, type),
      (.attribute, attribute), (.label, label), (.raw, label),
      (.link, link), (.inserted, inserted), (.deleted, deleted), (.error, error),
    ]
    return Dictionary(uniqueKeysWithValues: pairs.map { ($0, SRGBColor($1)) })
  }
}

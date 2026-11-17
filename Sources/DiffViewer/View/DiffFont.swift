import AppKit
import CoreText

/// The diff's font: a fixed-pitch family and a size, chosen in Settings and with View › Bigger and Smaller
/// (see docs/ux.md, "Text size").
///
/// Comment threads and the composer follow the size. The sidebar and toolbar follow the system.
nonisolated public struct DiffFont: Hashable, Sendable {
  /// A fixed-pitch family, such as "Menlo". Nil is the system's monospaced font, SF Mono.
  public var family: String?
  public var size: CGFloat

  public init(family: String? = nil, size: CGFloat = Self.defaultSize) {
    self.family = family?.isEmpty == false ? family : nil
    self.size = Self.clamped(size)
  }

  public static let standard = DiffFont()
  public static let defaultSize: CGFloat = 12
  /// The sizes Bigger and Smaller step through. Settings offers the same.
  public static let sizes: [CGFloat] = [9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, 32]

  /// Where the font is kept in user defaults. Only views and menu commands write these, so app tests, which
  /// run in the app, never change them.
  public static let familyKey = "DiffFontFamily"
  public static let sizeKey = "DiffFontSize"

  /// The font kept in user defaults, or the standard one.
  public static var current: DiffFont {
    let defaults = UserDefaults.standard
    let size = defaults.double(forKey: sizeKey)
    return DiffFont(family: defaults.string(forKey: familyKey), size: size > 0 ? CGFloat(size) : defaultSize)
  }

  /// The listed size nearest to `size`, so a size written by hand still matches a step.
  static func clamped(_ size: CGFloat) -> CGFloat {
    guard size.isFinite else { return defaultSize }
    return sizes.min { abs($0 - size) < abs($1 - size) } ?? defaultSize
  }

  /// The next size up, or nil at the largest.
  public static func bigger(than size: CGFloat) -> CGFloat? {
    sizes.first { $0 > size }
  }

  /// The next size down, or nil at the smallest.
  public static func smaller(than size: CGFloat) -> CGFloat? {
    sizes.last { $0 < size }
  }

  /// How much larger the text is than at the standard size: comment threads scale by this.
  public var scale: CGFloat { size / Self.defaultSize }

  /// The regular and bold faces at a size. A family that is not installed, or not fixed-pitch, falls back to
  /// the system's monospaced font, because the diff places ASCII by the advance of one character.
  @MainActor func faces(size: CGFloat) -> (regular: CTFont, bold: CTFont) {
    if let family, let regular = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size),
      regular.isFixedPitch
    {
      let bold = NSFontManager.shared.convert(regular, toHaveTrait: .boldFontMask)
      return (regular as CTFont, bold as CTFont)
    }
    return (
      NSFont.monospacedSystemFont(ofSize: size, weight: .regular) as CTFont,
      NSFont.monospacedSystemFont(ofSize: size, weight: .semibold) as CTFont
    )
  }

  /// The regular face, for previews in Settings.
  @MainActor public var nsFont: NSFont { faces(size: size).regular as NSFont }

  /// The installed fixed-pitch families, by name, for Settings. Reading the font collection can take tens
  /// of milliseconds, so this runs off the main actor.
  @concurrent public static func fixedPitchFamilies() async -> [String] {
    let attributes = [kCTFontTraitsAttribute: [kCTFontSymbolicTrait: CTFontSymbolicTraits.traitMonoSpace.rawValue]]
    let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
    let collection = CTFontCollectionCreateWithFontDescriptors([descriptor] as CFArray, nil)
    let matches = (CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor]) ?? []
    var families = Set<String>()
    for match in matches {
      guard let name = CTFontDescriptorCopyAttribute(match, kCTFontFamilyNameAttribute) as? String,
        !name.hasPrefix(".")
      else { continue }
      families.insert(name)
    }
    return families.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }
}

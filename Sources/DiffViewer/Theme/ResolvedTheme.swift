import AppKit

/// The palette for the view's appearance, plus the accent colours, resolved to Core Graphics colours.
///
/// Rows draw into bitmaps, so dynamic system colours are resolved once per appearance and accent colour.
/// The view resolves a new theme when either changes, and every row redraws.
struct ResolvedTheme {
  let palette: DiffPalette
  let isHighContrast: Bool
  /// Increases with each resolve, so a row drawn with an older theme knows to redraw.
  let generation: Int
  let accent: CGColor
  let cursorFill: CGColor
  let inactiveCursorFill: CGColor
  let inactiveCursorBar: CGColor
  let selection: CGColor
  let inactiveSelection: CGColor

  private let colors: [RGB: CGColor]

  @MainActor
  init(appearance: NSAppearance, increaseContrast: Bool, generation: Int) {
    palette = DiffPalette.for(appearance, increaseContrast: increaseContrast)
    isHighContrast = palette == .lightHighContrast || palette == .darkHighContrast
    self.generation = generation
    var accent = NSColor.controlAccentColor.cgColor
    var selection = NSColor.selectedTextBackgroundColor.cgColor
    var inactiveSelection = NSColor.unemphasizedSelectedTextBackgroundColor.cgColor
    var inactiveBar = NSColor.secondaryLabelColor.cgColor
    appearance.performAsCurrentDrawingAppearance {
      accent = NSColor.controlAccentColor.cgColor
      selection = NSColor.selectedTextBackgroundColor.cgColor
      inactiveSelection = NSColor.unemphasizedSelectedTextBackgroundColor.cgColor
      inactiveBar = NSColor.secondaryLabelColor.cgColor
    }
    self.accent = accent
    self.selection = selection
    self.inactiveSelection = inactiveSelection
    inactiveCursorBar = inactiveBar
    let fillAlpha: CGFloat = isHighContrast ? 0.22 : 0.13
    cursorFill = accent.copy(alpha: fillAlpha) ?? accent
    inactiveCursorFill = NSColor.gray.cgColor.copy(alpha: fillAlpha * 1.2) ?? inactiveBar
    var colors: [RGB: CGColor] = [:]
    let palette = palette
    for color in [
      palette.background, palette.text, palette.secondaryText, palette.addedBackground, palette.addedGutter,
      palette.addedMark, palette.removedBackground, palette.removedGutter, palette.removedMark, palette.filler,
      palette.fillerStripe, palette.collapsedBackground, palette.headerBackground, palette.separator,
      palette.placeholder,
    ] + palette.syntaxColors {
      colors[color] = color.cgColor
    }
    self.colors = colors
  }

  /// Whether two themes draw the same, ignoring their generations.
  func drawsLike(_ other: ResolvedTheme) -> Bool {
    palette == other.palette && accent == other.accent && selection == other.selection
      && inactiveSelection == other.inactiveSelection && inactiveCursorBar == other.inactiveCursorBar
  }

  /// A palette colour as a `CGColor`, shared rather than created per draw.
  func cg(_ color: RGB) -> CGColor { colors[color] ?? color.cgColor }
}

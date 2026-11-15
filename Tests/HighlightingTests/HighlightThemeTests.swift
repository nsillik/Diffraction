import Testing

@testable import Highlighting

@Suite struct HighlightThemeTests {
  @Test func contrastRatiosMatchWCAG() {
    #expect(SRGBColor(0x000000).contrastRatio(with: SRGBColor(0xFFFFFF)) == 21)
    #expect(SRGBColor(0x777777).contrastRatio(with: SRGBColor(0xFFFFFF)) > 4.47)
    #expect(SRGBColor(0x777777).contrastRatio(with: SRGBColor(0xFFFFFF)) < 4.49)
  }

  /// WCAG AA for normal text (4.5:1), and AAA (7:1) with Increase Contrast, against the text background and
  /// the added and removed line backgrounds.
  @Test(arguments: HighlightTheme.Appearance.allCases)
  func everyStyleMeetsItsContrastTarget(_ appearance: HighlightTheme.Appearance) {
    let palette = HighlightTheme.standard.palette(for: appearance)
    for style in HighlightStyle.allCases {
      for background in palette.backgrounds {
        let ratio = palette.color(for: style).contrastRatio(with: background)
        #expect(
          ratio >= appearance.minimumContrast,
          "\(appearance) \(style) \(palette.color(for: style)) on \(background): \(ratio)")
      }
    }
  }

  @Test(arguments: HighlightTheme.Appearance.allCases)
  func increasedContrastIsNeverLower(_ appearance: HighlightTheme.Appearance) {
    guard !appearance.increasesContrast else { return }
    let normal = HighlightTheme.standard.palette(for: appearance)
    let increased = HighlightTheme.standard.palette(
      for: appearance == .light ? .lightIncreasedContrast : .darkIncreasedContrast)
    for style in HighlightStyle.allCases {
      #expect(
        increased.color(for: style).contrastRatio(with: increased.background)
          >= normal.color(for: style).contrastRatio(with: normal.background), "\(appearance) \(style)")
    }
  }

  @Test func paletteHasAColourForEveryStyle() {
    let palette = HighlightTheme.standard.palette(for: .dark)
    #expect(palette.cgColors.count == HighlightStyle.allCases.count)
    #expect(palette.color(for: .variable) == palette.text)
    #expect(palette.color(for: .keyword) != palette.text)
  }

  @Test func colourIsNotTheOnlySignalForHeadingsAndEmphasis() {
    #expect(HighlightTheme.isBold(.heading))
    #expect(HighlightTheme.isBold(.strong))
    #expect(HighlightTheme.isItalic(.emphasis))
    #expect(!HighlightTheme.isBold(.keyword))
  }
}

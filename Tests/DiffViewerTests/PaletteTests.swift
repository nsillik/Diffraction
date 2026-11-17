import AppKit
import Highlighting
import Testing

@testable import DiffViewer

@Suite struct PaletteTests {
  @Test(arguments: DiffPalette.all.map(\.name))
  func textMeetsItsContrastTarget(_ name: String) {
    let (_, palette, minimum) = DiffPalette.all.first { $0.name == name }!
    var failures: [String] = []
    func check(_ foreground: RGB, _ label: String, on backgrounds: [(RGB, String)]) {
      for (background, backgroundLabel) in backgrounds {
        let ratio = foreground.contrast(with: background)
        if ratio < minimum { failures.append("\(label) on \(backgroundLabel): \(ratio)") }
      }
    }
    let lineBackgrounds = [
      (palette.background, "background"), (palette.addedBackground, "added"), (palette.removedBackground, "removed"),
    ]
    // Changed words sit behind text, never behind line numbers.
    let wordBackgrounds = [
      (palette.addedWordBackground, "added word"), (palette.removedWordBackground, "removed word"),
      (palette.matchBackground, "current match"),
    ]
    let allBackgrounds =
      lineBackgrounds + [
        (palette.addedGutter, "added gutter"), (palette.removedGutter, "removed gutter"), (palette.filler, "filler"),
        (palette.collapsedBackground, "collapsed"), (palette.headerBackground, "header"),
      ]
    check(palette.text, "text", on: allBackgrounds + wordBackgrounds)
    check(palette.secondaryText, "line numbers", on: allBackgrounds)
    check(palette.addedMark, "+", on: [(palette.addedGutter, "added gutter")])
    check(palette.removedMark, "\u{2212}", on: [(palette.removedGutter, "removed gutter")])
    for style in HighlightStyle.allCases {
      if let color = palette.color(for: style) { check(color, "\(style)", on: lineBackgrounds + wordBackgrounds) }
    }
    // A match's outline is a non-text cue, so it needs 3:1 against every line background (WCAG 1.4.11).
    for (background, label) in lineBackgrounds + wordBackgrounds where palette.matchOutline.contrast(with: background) < 3 {
      failures.append("match outline on \(label): \(palette.matchOutline.contrast(with: background))")
    }
    #expect(failures.isEmpty, "\(failures)")
  }

  @Test func contrastRatioMatchesWCAG() {
    #expect(RGB(0x000000).contrast(with: RGB(0xFFFFFF)) == 21)
    #expect(abs(RGB(0x777777).contrast(with: RGB(0xFFFFFF)) - 4.48) < 0.01)
  }

  @MainActor
  @Test func increaseContrastSelectsTheHighContrastPalettes() {
    let light = NSAppearance(named: .aqua)!
    let dark = NSAppearance(named: .darkAqua)!
    #expect(DiffPalette.for(light, increaseContrast: false) == .light)
    #expect(DiffPalette.for(dark, increaseContrast: false) == .dark)
    #expect(DiffPalette.for(light, increaseContrast: true) == .lightHighContrast)
    #expect(DiffPalette.for(dark, increaseContrast: true) == .darkHighContrast)
  }
}

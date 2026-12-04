import AppKit
import SwiftUI
import Testing

@testable import Diffraction

/// The toolbar's items keep one width whatever they say, and a pane's content never sets its size limits
/// (issues #47 and #48).
@MainActor
@Suite struct ToolbarLayoutTests {
  func width(_ view: some View) -> CGFloat {
    NSHostingView(rootView: view).fittingSize.width
  }

  @Test func theSessionButtonKeepsOneWidth() {
    let names = ["Any Session Here", "Copy Prompt", "Agent Session", "Session 6f3804fc", "nsillik-sandbar-ui-docs-4a"]
    let widths = names.map { name in width(SessionButton(name: name) {}) }
    #expect(Set(widths).count == 1, "\(zip(names, widths).map { "\($0): \($1)" })")
    #expect(widths[0] > 0)
  }

  /// In a narrow window the button is its icon alone, whatever the name.
  @Test func theNarrowSessionButtonIsItsIcon() {
    let narrow = ["Any Session Here", "nsillik-sandbar-ui-docs-4a"].map { width(SessionButton(name: $0, showsTitle: false) {}) }
    #expect(narrow[0] == narrow[1])
    #expect(narrow[0] < width(SessionButton(name: "Any Session Here") {}) - 50)
  }

  @Test func sendAndApproveKeepOneWidthTintedOrPlain() {
    var widths: [CGFloat] = []
    for isApprove in [false, true] {
      for isEnabled in [false, true] {
        widths.append(
          width(
            ReviewActionsCapsule(isProminent: isEnabled) {
              PrimaryReviewButtonFace(isApprove: isApprove, isEnabled: isEnabled) {}
            }))
      }
    }
    #expect(Set(widths).count == 1, "\(widths)")
  }

  /// The tinted capsule's label is black or white as `.glassProminent` draws it on each accent colour.
  @Test(arguments: [
    (0x007AFF, false), (0xE0383E, false), (0xF7821B, false), (0x62BA46, false), (0x953D96, false), (0xF74F9E, false),
    (0xFFC726, true), (0xFFC600, true),
  ])
  func theTintedLabelReadsOnEveryAccentColour(accent: Int, isBlack: Bool) {
    func part(_ shift: Int) -> Double { Double(accent >> shift & 0xFF) / 255 }
    let color = Color(.sRGB, red: part(16), green: part(8), blue: part(0)).resolve(in: EnvironmentValues())
    #expect(ReviewActionsLabelStyle.isBlack(on: color) == isBlack)
  }

  /// A pane reports no smallest size of its own, so its column's limits are the only ones.
  @Test func aPanesContentDoesNotSetItsSmallestSize() {
    let wide = Text("A label that would otherwise hold the pane open").fixedSize()
    let unpinned = NSHostingController(rootView: wide).sizeThatFits(in: .zero)
    let pinned = NSHostingController(rootView: wide.paneSizeFromColumnOnly()).sizeThatFits(in: .zero)
    #expect(unpinned.width > 100)
    #expect(pinned.width == 0)
  }
}

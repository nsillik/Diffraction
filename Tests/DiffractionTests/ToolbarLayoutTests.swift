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

  @Test func sendAndApproveKeepOneWidthInEitherStyle() {
    var widths: [CGFloat] = []
    for isApprove in [false, true] {
      for isEnabled in [false, true] {
        widths.append(width(PrimaryReviewButtonFace(isApprove: isApprove, isEnabled: isEnabled) {}))
      }
    }
    #expect(Set(widths).count == 1, "\(widths)")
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

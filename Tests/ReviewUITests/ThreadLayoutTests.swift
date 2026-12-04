import AppKit
import SwiftUI
import Testing

@testable import ReviewStore
@testable import ReviewUI

/// How threads are laid out: their padding follows the text's size, their messages keep to the width they are
/// given, and a narrow header's badges and controls wrap whole (issue #59).
@MainActor
@Suite struct ThreadLayoutTests {
  @Test func thePaddingFollowsTheTextsSize() {
    let standard = CommentSpacing(scale: 1)
    let large = CommentSpacing(scale: 2)
    #expect(CommentSpacing(scale: 1.5).horizontal == standard.horizontal * 1.5)
    #expect(large.horizontal == 22)
    #expect(large.vertical == standard.vertical * 2)
    #expect(large.header == standard.header * 2)
    #expect(large.betweenMessages == standard.betweenMessages * 2)
    #expect(large.belowAuthor == standard.belowAuthor * 2)

    var environment = EnvironmentValues()
    environment.commentTextScale = 2
    #expect(environment.commentSpacing == large)
  }

  /// In a column of the diff and in the inspector, at the standard size and larger ones. The header's layout
  /// always reports the width it is offered, so this looks at where the thread really draws.
  @Test(
    arguments: [(480, 1), (370, 1), (268, 1), (190, 1), (190, 17.0 / 12), (190, 32.0 / 12)] as [(CGFloat, CGFloat)],
    [false, true])
  func aThreadDrawsNothingInItsSidePadding(place: (width: CGFloat, scale: CGFloat), collapsed: Bool) throws {
    let model = ThreadModel(thread: ThreadModelTests.thread(status: .addressed, round: RoundID(1), replies: 3), actions: nil)
    model.anchor = .outdated(after: 2)
    model.isCollapsed = collapsed
    let margin: CGFloat = 60
    let host = NSHostingView(
      rootView: ThreadView(model: model).environment(\.commentTextScale, place.scale)
        .frame(width: place.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: place.width + margin, alignment: .leading)
        .background(Color.white))
    host.appearance = NSAppearance(named: .aqua)
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: image)

    let pixels = CGFloat(image.pixelsWide) / host.bounds.width
    func shade(_ x: CGFloat, _ row: Int) -> CGFloat {
      image.colorAt(x: Int(x * pixels), y: row)?.usingColorSpace(.deviceGray)?.whiteComponent ?? 1
    }
    let inset = CommentSpacing(scale: place.scale).horizontal
    var stray = 0
    for row in stride(from: 0, to: image.pixelsHigh, by: 2) {
      // Both sides' padding look alike, with the dividers across them, and there is nothing past the border.
      for x in stride(from: 3, to: inset - 2, by: 2) where abs(shade(x, row) - shade(place.width - x, row)) > 0.1 {
        stray += 1
      }
      for x in stride(from: place.width + 2, to: place.width + margin, by: 2) where shade(x, row) < 0.95 { stray += 1 }
    }
    #expect(stray == 0)
  }

  static func rows(
    width: CGFloat, narrowestTitle: CGFloat = 80, badges: [CGFloat], controls: CGFloat = 80,
    narrowControls: CGFloat = 80
  ) -> [[Int]] {
    ThreadHeaderLayout.rows(
      width: width, title: 110, narrowestTitle: narrowestTitle, badges: badges, controls: controls,
      narrowControls: narrowControls
    ).rows
  }

  @Test func aWideHeaderIsOneLine() {
    #expect(Self.rows(width: 300, badges: [60]) == [[0, 1, 2]])
  }

  /// In the inspector, the badges go below the title and the controls, and wrap whole.
  @Test func aNarrowHeadersBadgesGoBelowItsTitle() {
    #expect(Self.rows(width: 170, badges: [65, 60]) == [[0, 3], [1, 2]])
    #expect(Self.rows(width: 170, badges: [100, 90]) == [[0, 3], [1], [2]])
  }

  /// The end of the location stays readable: the controls move rather than squeeze it to a letter.
  @Test func controlsThatWouldSqueezeTheTitleFollowTheBadges() {
    #expect(Self.rows(width: 168, narrowestTitle: 117, badges: [85, 76]) == [[0], [1, 2], [3]])
    #expect(Self.rows(width: 168, narrowestTitle: 117, badges: [60]) == [[0], [1, 2]])
    #expect(Self.rows(width: 116, narrowestTitle: 110, badges: [116, 100]) == [[0], [1], [2], [3]])
  }

  /// A collapsed thread's message count never makes its header taller than the expanded one.
  @Test func theCountGivesWayBeforeTheBadgesMove() {
    #expect(Self.rows(width: 340, badges: [65, 60], controls: 150, narrowControls: 84) == [[0, 1, 2, 3]])
    #expect(Self.rows(width: 340, badges: [65, 60], controls: 84, narrowControls: 84) == [[0, 1, 2, 3]])
  }

  /// On more than one line, the controls stay whole where their line has room.
  @Test func theCountStaysWhereItsLineHasRoom() {
    func controls(width: CGFloat) -> CGFloat {
      ThreadHeaderLayout.rows(
        width: width, title: 110, narrowestTitle: 80, badges: [65, 60], controls: 150, narrowControls: 84
      ).controls
    }
    #expect(controls(width: 410) == 150)
    #expect(controls(width: 340) == 84)
    #expect(controls(width: 250) == 150)
    #expect(controls(width: 180) == 84)
  }
}

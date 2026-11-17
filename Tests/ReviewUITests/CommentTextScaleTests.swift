import AppKit
import Testing

@testable import ReviewUI

/// Comment text follows the diff's size (see docs/ux.md, "Text size").
@MainActor
@Suite struct CommentTextScaleTests {
  @Test func theFieldsTextFollowsItsSize() {
    let view = CommentTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    view.string = "A comment\nover two lines"
    #expect(view.font?.pointSize == 12)
    let standard = view.height(forWidth: 300)

    view.fontSize = 24

    #expect(view.font?.pointSize == 24)
    #expect(view.height(forWidth: 300) > standard * 1.6)
    // Typed text keeps the size too.
    view.insertText(" more", replacementRange: NSRange(location: view.string.utf16.count, length: 0))
    let typed = view.textStorage?.attribute(.font, at: view.string.utf16.count - 1, effectiveRange: nil) as? NSFont
    #expect(typed?.pointSize == 24)
  }
}

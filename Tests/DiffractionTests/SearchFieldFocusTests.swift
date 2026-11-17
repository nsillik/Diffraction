import AppKit
import SwiftUI
import Testing

@testable import Diffraction

/// ⌘F and `/` give the search field the keys, in the find bar of a narrow window too (issue #34).
@MainActor
@Suite struct SearchFieldFocusTests {
  /// The find bar and the diff, in a window, with the search field in the find bar, as in a narrow window.
  func host(_ model: ComparisonWindowModel) -> (NSWindow, NSHostingView<DiffDetailView>) {
    let hosting = NSHostingView(rootView: DiffDetailView(model: model, searchInFindBar: true))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    return (window, hosting)
  }

  /// Lets SwiftUI lay out and the main queue run until the search field has the keys, a bounded number of
  /// turns, with no clock.
  func searchFieldHasKeys(_ window: NSWindow, _ hosting: NSView) async -> Bool {
    for _ in 0..<200 {
      hosting.layoutSubtreeIfNeeded()
      if let editor = window.firstResponder as? NSTextView, (editor.delegate as AnyObject?) is FocusingSearchField { return true }
      await Task.yield()
    }
    return false
  }

  @Test func theFindBarsFieldTakesTheKeysWhenAskedFor() async {
    let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
    let (window, hosting) = host(model)
    #expect(!(window.firstResponder is NSTextView))

    model.findRequested()

    #expect(await searchFieldHasKeys(window, hosting))
    #expect(model.isSearchFieldFocused)
  }

  /// A request while the window still thinks the field has the keys, as after they went elsewhere without
  /// the field noticing, is answered too.
  @Test func aSecondRequestIsAnsweredWhenTheFieldLostTheKeys() async {
    let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
    let (window, hosting) = host(model)
    model.findRequested()
    #expect(await searchFieldHasKeys(window, hosting))
    window.makeFirstResponder(nil)
    model.isSearchFieldFocused = true

    model.findRequested()

    #expect(await searchFieldHasKeys(window, hosting))
  }
}

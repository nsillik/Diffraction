import AppKit
import ReviewStore
import SwiftUI
import Testing

@testable import ReviewUI

/// The note field's size, keys, and focus (issue #76).
@MainActor
@Suite struct NoteFieldTests {
  func host(_ model: ComposerModel, restriction: String? = nil) -> (NSWindow, NSView) {
    let hosting = NSHostingView(rootView: NoteField(model: model, restriction: restriction).frame(width: 300))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    return (window, hosting)
  }

  func textView(in view: NSView) -> CommentTextView? {
    if let view = view as? CommentTextView { return view }
    return view.subviews.lazy.compactMap { textView(in: $0) }.first
  }

  /// Lets SwiftUI and the main queue run until a condition holds, a bounded number of turns.
  func settle(_ hosting: NSView, until condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
      hosting.layoutSubtreeIfNeeded()
      if condition() { return true }
      await Task.yield()
    }
    return false
  }

  @Test func theHeightGrowsToSixLinesAndStops() {
    let view = CommentTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
    func height(_ lines: Int) -> CGFloat {
      view.string = Array(repeating: "x", count: lines).joined(separator: "\n")
      return view.height(forWidth: 280, maximumLines: NoteTextEditor.maximumLines)
    }
    let one = height(1)
    #expect(height(0) == one)
    #expect(height(3) > one)
    #expect(height(6) > height(3))
    #expect(height(20) <= height(6) + 1)
  }

  /// Past six lines the text scrolls, and the line being typed stays in view.
  @Test func typingPastSixLinesKeepsTheCaretInView() async throws {
    let model = ComposerModel(target: .review, actions: nil)
    let (window, hosting) = host(model)
    let field = try #require(textView(in: hosting))
    window.makeFirstResponder(field)
    let oneLine = try #require(field.enclosingScrollView).frame.height
    for index in 0..<12 { field.insertText("line \(index)\n", replacementRange: field.selectedRange()) }
    let scrollView = try #require(field.enclosingScrollView)
    let sixLines = field.height(forWidth: scrollView.contentSize.width, maximumLines: NoteTextEditor.maximumLines)
    #expect(sixLines > oneLine)
    #expect(await settle(hosting) { abs(scrollView.frame.height - sixLines) < 1 })
    field.scrollRangeToVisible(field.selectedRange())
    #expect(scrollView.documentVisibleRect.minY > 0)
    #expect(field.frame.height > scrollView.contentSize.height)
  }

  /// The shortcut can come before the field exists, as with the inspector closed.
  @Test func aRequestMadeBeforeTheFieldAppearsIsAnsweredOnce() async throws {
    let model = ComposerModel(target: .review, actions: nil)
    model.requestFocus()
    let (window, hosting) = host(model)
    let field = try #require(textView(in: hosting))
    #expect(await settle(hosting) { window.firstResponder === field })

    // Reopening the inspector without the shortcut leaves the keys alone.
    let (second, secondHosting) = host(model)
    #expect(await !settle(secondHosting) { second.firstResponder is CommentTextView })
  }

  @Test func theFieldIsOffWhenTheReviewTakesNoComments() throws {
    let model = ComposerModel(target: .review, actions: nil)
    let (_, hosting) = host(model, restriction: "Not here")
    let field = try #require(textView(in: hosting))
    #expect(!field.isEditable)
    #expect(field.accessibilityHelp() == "Not here")
    #expect(field.accessibilityLabel() == "Note to agent")
  }

  /// A commit can be shown while the field has the keys and a note in it.
  @Test func aFieldTurnedOffSavesNothingAndGivesUpTheKeys() async throws {
    let actions = Actions()
    let model = ComposerModel(target: .review, actions: actions)
    let hosting = NSHostingView(rootView: NoteField(model: model, restriction: nil))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    let field = try #require(textView(in: hosting))
    window.makeFirstResponder(field)
    field.insertText("Half a note", replacementRange: NSRange(location: 0, length: 0))

    hosting.rootView = NoteField(model: model, restriction: "Not here")
    #expect(await settle(hosting) { !field.isEditable && window.firstResponder !== field })
    field.onSubmit?()
    for _ in 0..<20 { await Task.yield() }
    #expect(actions.saved.isEmpty)
    #expect(model.text == "Half a note")
    #expect(actions.closed == 1)
  }

  /// Closing the inspector leaves the field, even with no diff on screen to take the keys, such as beside an image.
  @Test func leavingTheFieldGivesUpTheKeysOnlyIfItHasThem() async throws {
    let actions = Actions()
    let model = ComposerModel(target: .review, actions: actions)
    let (window, hosting) = host(model)
    let field = try #require(textView(in: hosting))
    model.leaveField()
    #expect(actions.closed == 0)

    window.makeFirstResponder(field)
    model.leaveField()
    #expect(actions.closed == 1)
    #expect(window.firstResponder === window)

    // A field that left its window while it had the keys asks for nothing later.
    window.makeFirstResponder(field)
    window.contentView = nil
    model.leaveField()
    #expect(actions.closed == 1)
  }

  @Test func theHeightFollowsTheTextSize() async throws {
    let model = ComposerModel(target: .review, actions: nil)
    let hosting = NSHostingView(rootView: NoteField(model: model, restriction: nil).environment(\.commentTextScale, 1))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    let scrollView = try #require(textView(in: hosting)?.enclosingScrollView)
    let before = scrollView.frame.height
    hosting.rootView = NoteField(model: model, restriction: nil).environment(\.commentTextScale, 2)
    #expect(await settle(hosting) { scrollView.frame.height > before + 8 })
  }

  /// Saving clears the field, even before SwiftUI updates, and undo must not reach into text that is gone.
  @Test func savingClearsTheFieldAndUndoIsHarmless() async throws {
    let actions = Actions()
    let model = ComposerModel(target: .review, actions: actions)
    let (window, hosting) = host(model)
    let field = try #require(textView(in: hosting))
    window.makeFirstResponder(field)
    field.insertText("A long enough note", replacementRange: NSRange(location: 0, length: 0))
    #expect(model.text == "A long enough note")

    field.onSubmit?()

    #expect(await settle(hosting) { field.string.isEmpty })
    #expect(actions.saved == ["A long enough note"])
    // The field keeps the keys for the next note.
    #expect(window.firstResponder === field)
    field.undoManager?.undo()
    #expect(field.string.isEmpty)
  }

  /// Saves notes as the window does: the text is kept, and the field cleared.
  final class Actions: ReviewActions {
    var saved: [String] = []
    var closed = 0

    func submit(_ composer: ComposerModel) async throws {
      saved.append(composer.text)
      composer.replaceText("")
    }
    func reply(to comment: CommentID, body: String) async throws {}
    func setStatus(_ status: CommentStatus, of comment: CommentID) async throws {}
    func edit(_ comment: CommentID, body: String) async throws {}
    func delete(_ comment: CommentID) async throws {}
    func close(_ composer: ComposerModel, keepingText: Bool) { closed += 1 }
    func returnFocusToDiff() {}
  }
}

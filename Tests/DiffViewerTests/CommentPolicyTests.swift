import AppKit
import Foundation
import Git
import Testing

@testable import DiffViewer

/// What each diff lets the reader comment on (issue #38), against ``Fixture``'s rows.
extension DiffViewModelTests {
  static let removedReason = "Removed since round 2, so it cannot be commented on. Comment on the lines that replaced it."

  func requests(of model: DiffViewModel) -> () -> [CommentRequest] {
    var requests: [CommentRequest] = []
    model.commentRequested = { requests.append($0) }
    return { requests }
  }

  @Test func theReviewsDiffTakesCommentsOnEitherSide() {
    let (model, view) = makeModel()
    let requested = requests(of: model)
    model.click(row: 4, side: .old)
    #expect(model.commentAtCursor())
    #expect(requested() == [CommentRequest(target: .lines(path: "a.swift", side: .old, lines: 7...7), fileIndex: 0)])
    #expect(view.explanations.isEmpty)
  }

  @Test func theChangesSinceARoundTakeCommentsOnTheNewSide() {
    let (model, view) = makeModel()
    model.commentPolicy = .newSide(removedLineReason: Self.removedReason)
    let requested = requests(of: model)

    // A new line.
    model.click(row: 3, side: .new)
    #expect(model.commentAtCursor())
    // The old side of an unchanged line is the same text, so the comment goes to its new side.
    model.commentOnLine(row: 5, side: .old)
    #expect(
      requested() == [
        CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 6...6), fileIndex: 0),
        CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 7...7), fileIndex: 0),
      ])

    // A removed line is only in the round's snapshot: `c` and a click on its number say why, at the line.
    model.click(row: 4, side: .old)
    #expect(model.commentAtCursor())
    model.commentOnLine(row: 3, side: .old)
    #expect(requested().count == 2)
    #expect(view.explanations.map(\.reason) == [Self.removedReason, Self.removedReason])
    #expect(view.explanations.map(\.row) == [4, 3])
    #expect(model.commentRestriction(row: 4, side: .old) == Self.removedReason)
    #expect(model.commentRestriction(row: 5, side: .old) == nil)
    #expect(model.commentRestriction(row: 4, side: .new) == nil)

    // A range on the old side that includes a removed line cannot take one either.
    model.select(.lines(side: .old, from: 2, to: 5))
    #expect(model.commentTargetAtCursor == .unavailable(Self.removedReason))
    #expect(model.commentRequestAtCursor == nil)
    // Unchanged lines alone go to their new side.
    model.select(.lines(side: .old, from: 5, to: 6))
    #expect(model.commentRequestAtCursor == CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 7...8), fileIndex: 0))

    // File and review comments do not depend on a side.
    #expect(model.allowsComments)
    model.commentOnFile(1)
    #expect(requested().last == CommentRequest(target: .file(path: "b.swift"), fileIndex: 1))
  }

  @Test func aCommitsDiffTakesNoCommentsAndSaysWhy() {
    let (model, view) = makeModel()
    model.commentPolicy = .nothing(reason: "Comments belong to the whole range.")
    let requested = requests(of: model)

    model.click(row: 3, side: .new)
    #expect(model.commentAtCursor())
    model.commentOnLine(row: 9, side: .new)
    model.commentOnFile(0)

    #expect(requested().isEmpty)
    #expect(!model.allowsComments)
    #expect(view.explanations.map(\.reason) == ["Comments belong to the whole range.", "Comments belong to the whole range."])
    #expect(model.commentRestriction(row: 9, side: .new) == "Comments belong to the whole range.")
  }
}

extension AttachmentViewTests {
  /// A removed line in the changes since a round says why it cannot take a comment: in a popover at the line,
  /// and in the gutter button's tooltip on hover.
  @Test func aRemovedLineSaysWhyAtTheLine() {
    let (model, scrollView, _, provider) = makeView()
    model.commentPolicy = .newSide(removedLineReason: DiffViewModelTests.removedReason)
    var requested: [CommentRequest] = []
    model.commentRequested = { requested.append($0) }

    model.commentOnLine(row: 4, side: .old)

    #expect(requested.isEmpty)
    #expect(provider.made.isEmpty)
    let explanation = scrollView.diffView.explanation
    // The test window is never on screen, so the popover is made but not shown.
    #expect(explanation != nil)
    let label = explanation?.contentViewController?.view.subviews.compactMap { $0 as? NSTextField }.first
    #expect(label?.stringValue == DiffViewModelTests.removedReason)
    explanation?.close()

    let button = scrollView.diffView.gutterButton
    button.restriction = model.commentRestriction(row: 4, side: .old)
    #expect(button.toolTip == DiffViewModelTests.removedReason)
    button.restriction = model.commentRestriction(row: 3, side: .new)
    #expect(button.toolTip == "Comment on this line")
  }
}

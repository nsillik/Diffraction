import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// The inspector's note field, which adds review comments (issue #76).
extension WindowReviewModelTests {
  @Test func aNoteBecomesADraftReviewCommentAndClearsTheField() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    for (index, text) in ["Run the formatter.", "Update the docs.", "Then commit."].enumerated() {
      review.note.text = text
      await review.note.submitTapped()
      #expect(review.note.errorMessage == nil)
      #expect(review.note.text.isEmpty)
      await waitUntil { review.threads.count == index + 1 }
    }
    #expect(review.threads.map(\.comment.body) == ["Run the formatter.", "Update the docs.", "Then commit."])
    #expect(review.threads.allSatisfy { $0.comment.scope == .review && $0.comment.isDraft })
    // No composer opens in the diff.
    #expect(review.composers.isEmpty)
  }

  /// Text typed while a note is saved belongs to the next one, and the saved note never comes back.
  @Test func typingWhileANoteIsSavedStartsTheNextOne() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer {
      observer.cancel()
      withExtendedLifetime(diff) {}
    }
    review.note.text = "Run the formatter."
    let saving = Task { await review.note.submitTapped() }
    await waitUntil { review.note.text.isEmpty }
    review.note.text = "Update the docs."
    await saving.value
    await waitUntil { review.threads.count == 1 }
    #expect(review.threads.map(\.comment.body) == ["Run the formatter."])
    #expect(review.note.text == "Update the docs.")
  }

  @Test func aNoteThatCannotBeSavedComesBack() async {
    let (review, diff) = make()
    defer { withExtendedLifetime(diff) {} }
    let tooLong = String(repeating: "x", count: ReviewStore.maximumBodyBytes + 1)
    review.note.text = tooLong
    let saving = Task { await review.note.submitTapped() }
    await waitUntil { review.note.text.isEmpty }
    // It still counts as unsaved meanwhile.
    #expect(review.unsavedComments.map(\.description) == ["a note in the inspector"])
    review.note.text = "Next"
    await saving.value
    #expect(review.note.text == tooLong + "\nNext")
    #expect(review.note.errorMessage != nil)
  }

  @Test func escapeKeepsTheNoteAndItCountsAsUnsaved() {
    let (review, diff) = make()
    defer { withExtendedLifetime(diff) {} }
    review.note.text = "Half a thought"
    review.note.escapePressed()
    #expect(review.note.text == "Half a thought")
    #expect(review.unsavedComments.map(\.description) == ["a note in the inspector"])
    review.note.text = " \n"
    #expect(review.unsavedComments.isEmpty)
  }

  @Test func commentingOnTheReviewOpensTheInspectorAndFocusesTheNote() {
    let (review, diff) = make()
    var opened = 0
    review.showNoteField = { opened += 1 }
    review.commentOnReview()
    // `C` in the diff.
    diff.commentRequested?(CommentRequest(target: .review, fileIndex: nil))
    #expect(opened == 2)
    #expect(review.note.focusRequest == 2)
    #expect(review.composers.isEmpty)
    #expect(diff.attachments.isEmpty)
  }
}

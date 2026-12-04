import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// Commenting in "Changes since my review" (issue #38): the new side is the review's, so a comment started
/// there anchors to the review's diff and shows in both.
extension WindowReviewModelTests {
  @Test func aCommentOnTheNewSideOfTheChangesSinceJoinsTheReview() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(headCommit: { nil })
    await waitUntil { review.rounds.count == 1 }
    let since = ChangesSinceModel(round: review.rounds[0], repositoryName: "project")
    withTestDependencies { since.reload(review: review) }
    await waitUntil { since.diff != nil && !since.isLoading }
    let changes = try #require(since.diff)
    // The sent file thread shows here too.
    #expect(changes.attachments.map(\.placement) == [.file(path: "a.swift")])

    // What `c` on new line 2 asks for (the policy is tested in DiffViewer).
    changes.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...2), fileIndex: 0))
    let composer = try #require(review.composers.first)
    let id = WindowReviewModel.attachmentID(composer)
    #expect(changes.attachments.contains(InlineAttachment(id: id, placement: .line(path: "a.swift", side: .new, line: 2))))
    composer.text = "Name this better."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 2 }

    let thread = try #require(review.threads.last)
    #expect(thread.comment.side == .new)
    #expect(thread.comment.lines == 2...2)
    // It keeps the text it was written on, the code now, which is the review's new side.
    #expect(thread.comment.fileVersion == Self.newText.id.rawValue)
    let placement = InlineAttachment.Placement.line(path: "a.swift", side: .new, line: 2)
    await waitUntil { changes.attachments.contains(InlineAttachment(id: WindowReviewModel.attachmentID(thread), placement: placement)) }
    // The review's diff shows it too.
    let diff = try #require(changes.attachmentProvider as? WindowReviewModel)
    #expect(diff === review)
  }

  @Test func aNoteShowsInTheChangesSinceToo() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(headCommit: { nil })
    await waitUntil { review.rounds.count == 1 }
    let since = ChangesSinceModel(round: review.rounds[0], repositoryName: "project")
    withTestDependencies { since.reload(review: review) }
    await waitUntil { since.diff != nil && !since.isLoading }

    let changes = try #require(since.diff)
    let before = review.threads.count
    review.note.text = "Run the formatter."
    await review.note.submitTapped()
    await waitUntil { review.threads.count == before + 1 }

    let thread = try #require(review.threads.last)
    #expect(changes.attachments.contains(InlineAttachment(id: WindowReviewModel.attachmentID(thread), placement: .top)))
  }

  @Test func aCommitsDiffSaysWhyItTakesNoComments() {
    guard case let .nothing(reason) = CommitDiffModel.commentPolicy else {
      Issue.record("A commit's diff takes comments")
      return
    }
    #expect(reason.contains("All Changes"))
  }

  /// A file the agent reverted to the base is in the changes since but not in the review, so it takes no
  /// comment there, with the reason.
  @Test func aFileBackAtTheBaseTakesNoCommentInTheChangesSince() {
    let round = Round(id: RoundID(1), reviewID: ReviewID(1), number: 2, sentAt: Date())
    let policy = ChangesSinceModel.commentPolicy(point: .round(round), document: Self.document, reviewedPaths: [])
    guard case let .newSide(removed, unavailable) = policy else {
      Issue.record("The changes since take no comments")
      return
    }
    #expect(removed.hasPrefix("Removed since round 2"))
    #expect(
      unavailable == [
        "a.swift":
          "a.swift now matches the review's base, so it is not in the review and cannot be commented on. Comment on the review instead."
      ])
    #expect(
      ChangesSinceModel.commentPolicy(point: .round(round), document: Self.document, reviewedPaths: ["a.swift"])
        == .newSide(removedLineReason: removed))
  }
}

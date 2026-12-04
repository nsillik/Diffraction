import AppKit
import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// The warning before sending or approving with comments typed but not saved (issue #61).
extension WindowReviewModelTests {
  @Test func everyKindOfUnsavedCommentIsListed() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    _ = await diff.content(file: 0, side: .new)
    #expect(review.unsavedComments.isEmpty)

    // A thread to reply in and edit.
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let first = try #require(review.composers.first)
    first.text = "Split it"
    await first.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    let thread = try #require(review.threads.first)

    // An empty composer, an unchanged edit, and blank text are not unsaved.
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...3), fileIndex: 0))
    thread.editTapped()
    thread.replyDraft = "  \n"
    #expect(review.unsavedComments.isEmpty)

    let composer = try #require(review.composers.first)
    composer.text = "Rename these"
    thread.editDraft = "Split it in two"
    thread.replyDraft = "And the tests"
    // A file comment closed with Escape keeps its text, out of sight. A note stays in the inspector's field.
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let fileComposer = try #require(review.composers.last)
    fileComposer.text = "Overall, fine"
    fileComposer.escapePressed()
    review.note.text = "Run the formatter"

    #expect(review.unsavedComments.map(\.description) == [
      "a new comment on a.swift, lines 2\u{2013}3", "a note in the inspector", "an edit of \(thread.id)",
      "a reply in \(thread.id)", "a closed comment on a.swift",
    ])
    #expect(review.unsavedComments.map(\.kind) == [.new, .new, .edit, .reply, .keptFromEscape])

    // Revealing a closed comment opens its composer again, with its text.
    review.unsavedComments[4].reveal()
    #expect(review.composers.last?.target == .file(path: "a.swift"))
    #expect(review.composers.last?.text == "Overall, fine")
    #expect(review.unsavedComments.map(\.kind) == [.new, .new, .new, .edit, .reply])
  }

  @Test func revealingPutsTheKeysInTheComment() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    let before = composer.focusRequest
    review.unsavedComments.first?.reveal()
    #expect(composer.focusRequest == before + 1)

    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    let thread = try #require(review.threads.first)
    thread.isCollapsed = true
    thread.replyDraft = "More"
    review.unsavedComments.first?.reveal()
    #expect(!thread.isCollapsed)
    #expect(thread.replyFocusRequest == 1)
    #expect(thread.editFocusRequest == 0)
  }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct UnsavedCommentsPromptTests {
  static func comment(_ description: String, _ kind: WindowReviewModel.UnsavedComment.Kind = .new)
    -> WindowReviewModel.UnsavedComment
  {
    WindowReviewModel.UnsavedComment(kind: kind, description: description) {}
  }

  @Test func theAlertSaysHowManyAndWhere() {
    let prompt = UnsavedCommentsPrompt(
      action: .send, comments: [Self.comment("a reply in c4", .reply), Self.comment("a new comment on Foo.swift, line 12")])
    #expect(prompt.title == "2 Comments Aren't Saved")
    #expect(
      prompt.message
        == "\u{2022} A reply in c4\n\u{2022} A new comment on Foo.swift, line 12\n\nSending leaves them out, and keeps their text where it is.")
    #expect(prompt.proceedTitle == "Send Anyway")

    let approval = UnsavedCommentsPrompt(
      action: .approve,
      comments: [Self.comment("a new review comment"), Self.comment("an edit of c2", .edit), Self.comment("a closed comment on a.swift", .keptFromEscape)])
    #expect(approval.title == "3 Comments Aren't Saved")
    #expect(approval.proceedTitle == "Approve Anyway")
    #expect(
      approval.message
        == "\u{2022} A new review comment\n\u{2022} An edit of c2\n\u{2022} A closed comment on a.swift\n\nApproving leaves them out, and keeps their text where it is. A closed comment's text was kept when it was closed with Escape, and comes back when you start that comment again.")
    let close = UnsavedCommentsPrompt(action: .close, comments: [Self.comment("a note in the inspector", .new)])
    #expect(close.proceedTitle == "Close Anyway")
    #expect(close.message == "\u{2022} A note in the inspector\n\nClosing the window discards its text.")

    let one = UnsavedCommentsPrompt(action: .sendAgain, comments: [Self.comment("a reply in c1", .reply)])
    #expect(one.title == "1 Comment Isn't Saved")
    #expect(one.message == "\u{2022} A reply in c1\n\nSending leaves it out, and keeps its text where it is.")
    let checkpoint = UnsavedCommentsPrompt(action: .markReviewed, comments: [Self.comment("a reply in c1", .reply)])
    #expect(checkpoint.proceedTitle == "Mark Anyway")
    #expect(checkpoint.message.hasSuffix("Marking the code reviewed leaves it out, and keeps its text where it is."))
  }

  /// Cancel is the default, so Return never sends without the comments.
  @Test func cancelIsTheDefaultButton() {
    let alert = UnsavedCommentsPrompt(action: .send, comments: [Self.comment("a reply in c4", .reply)]).makeAlert()
    #expect(alert.buttons.map(\.title) == ["Send Anyway", "Cancel"])
    #expect(alert.buttons.map(\.keyEquivalent) == ["", "\r"])
    #expect(UnsavedCommentsPrompt.proceeds(.alertFirstButtonReturn))
    #expect(!UnsavedCommentsPrompt.proceeds(.alertSecondButtonReturn))

    // Escape in the alert cancels too; other keys, and Escape elsewhere, pass.
    // An event names its window by number, which a window has once it is shown.
    let other = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    alert.window.orderFront(nil)
    other.orderFront(nil)
    defer {
      alert.window.orderOut(nil)
      other.orderOut(nil)
    }
    func key(_ characters: String, _ code: UInt16, in window: NSWindow) -> NSEvent {
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
    #expect(UnsavedCommentsPrompt.isEscape(key("\u{1b}", 53, in: alert.window), in: alert.window))
    #expect(!UnsavedCommentsPrompt.isEscape(key("\r", 36, in: alert.window), in: alert.window))
    #expect(!UnsavedCommentsPrompt.isEscape(key("\u{1b}", 53, in: other), in: alert.window))
  }
}

/// The window asks before every send and approval, and only when something is unsaved.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UnsavedCommentsWindowTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("UnsavedCommentsWindowTests-\(UUID().uuidString)")
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  @Test func approvingAsksFirstAndCancelSendsNothing() async throws {
    let repository = repository
    let store = store
    try await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in SampleDiff.document(following: following) },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: 1_800_000_000)
      $0.snapshots = SnapshotClient { _ in SnapshotResult(tree: ObjectID(String(repeating: "c", count: 40)), contentNotKept: []) }
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let review = try #require(model.review)
      let task = Task { await review.observe() }
      defer { task.cancel() }
      var asked: [UnsavedCommentsPrompt] = []
      var answer = false
      model.confirmUnsavedComments = { prompt in
        asked.append(prompt)
        return answer
      }

      // A composer with text, which an approval would leave out.
      let path = SampleDiff.document.files[2].path
      model.diff?.commentRequested?(CommentRequest(target: .file(path: path), fileIndex: 2))
      let composer = try #require(review.composers.first)
      composer.text = "Not this"
      #expect(model.canApprove)

      await model.approveTapped(notifies: false)
      #expect(asked.map(\.action) == [.approve])
      #expect(asked.first?.comments.map(\.description) == ["a new comment on \(path)"])
      #expect(composer.focusRequest == 1)
      let key = ReviewKey(repository: repository, comparison: .workingTree)
      #expect(try await store.draftReview(for: key) == nil)

      // Approve Anyway approves, and keeps the composer and its text.
      answer = true
      await model.approveTapped(notifies: false)
      #expect(asked.count == 2)
      await waitUntil { review.rounds.count == 1 }
      #expect(review.rounds.first?.approved == true)
      #expect(review.composers.first?.text == "Not this")

      // Closing the window would lose it, so that asks too.
      #expect(!model.canCloseWithoutAsking)
      #expect(await model.mayClose())
      #expect(asked.last?.action == .close)
      asked.removeLast()

      // With nothing unsaved, nothing is asked.
      composer.text = " "
      #expect(model.canCloseWithoutAsking)
      await model.sendAgainTapped()
      #expect(asked.count == 2)
    }
  }
}

import AppKit
@testable import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// Where a file comment goes when its file leaves the diff, comes back, or is renamed (issue #77).
extension WindowReviewModelTests {
  /// Saves a file comment on `a.swift`, with a reply, and waits for its thread.
  private func commentOnFile(_ review: WindowReviewModel, _ diff: DiffViewModel) async throws -> ThreadModel {
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Drop this file."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    let thread = try #require(review.threads.first)
    _ = try await store.reply(to: thread.id, body: "Dropped.", by: .user)
    await waitUntil { thread.thread.replies.count == 1 }
    return thread
  }

  /// A document with one tracked file, `path`, changed from `base`, following the one on screen.
  private func document(changing path: String, from base: String, after diff: DiffViewModel) -> DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(Self.base), head: .workingTree),
      generation: diff.document.generation + 1, firstRowID: diff.document.nextRowID)
    builder.appendTextFile(
      status: path == base ? .modified : .renamed(from: base, similarity: 90),
      old: FileSide(path: base, mode: .regular, blob: Self.withoutTax.id, lineCount: 2),
      new: FileSide(path: path, mode: .regular, blob: Self.newText.id, lineCount: 3),
      hunks: [.init(oldStart: 1, oldCount: 2, newStart: 1, newCount: 3, lines: [.context, .added, .context])])
    return builder.build()
  }

  /// Deleting an untracked file, or reverting a tracked one to the base, removes it from the diff.
  @Test(arguments: [false, true])
  func aFileCommentIsOutdatedWhileItsFileIsNotInTheDiff(tracked: Bool) async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    func shown() -> DiffDocument {
      tracked ? document(changing: "a.swift", from: "a.swift", after: diff) : document(showing: Self.newText, after: diff)
    }
    diff.replaceDocument(shown())
    review.documentDidChange()
    let thread = try await commentOnFile(review, diff)
    let (scrollView, window) = show(diff)
    defer { withExtendedLifetime(window) {} }
    let id = WindowReviewModel.attachmentID(thread)
    #expect(!thread.opensInInspector)
    #expect(scrollView.diffView.attachmentRows[id] == 0)

    diff.replaceDocument(document(adding: [("b.swift", Self.editedText)], after: diff))
    review.documentDidChange()
    // The inspector opens an outdated thread in place, and counts it.
    #expect(thread.isOutdated)
    #expect(thread.opensInInspector)
    #expect(thread.anchorDescription == "a.swift")
    #expect(scrollView.diffView.attachmentRows[id] == nil)
    #expect(scrollView.diffView.attachmentViews[id]?.isHidden == true)

    // The file comes back, and so does the thread, which then closes in the inspector.
    diff.replaceDocument(shown())
    review.documentDidChange()
    #expect(!thread.opensInInspector)
    #expect(scrollView.diffView.attachmentRows[id] == 0)
    #expect(scrollView.diffView.attachmentViews[id]?.isHidden == false)
  }

  @Test func aFileCommentFollowsARename() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    diff.replaceDocument(document(changing: "a.swift", from: "a.swift", after: diff))
    review.documentDidChange()
    let thread = try await commentOnFile(review, diff)
    let (scrollView, window) = show(diff)
    defer { withExtendedLifetime(window) {} }
    let id = WindowReviewModel.attachmentID(thread)

    diff.replaceDocument(document(changing: "renamed.swift", from: "a.swift", after: diff))
    review.documentDidChange()
    #expect(!thread.isOutdated)
    #expect(thread.anchorDescription == "renamed.swift")
    #expect(scrollView.diffView.attachmentRows[id] == 0)

    diff.replaceDocument(document(changing: "a.swift", from: "a.swift", after: diff))
    review.documentDidChange()
    #expect(thread.anchorDescription == "a.swift")
    #expect(scrollView.diffView.attachmentRows[id] == 0)
  }

  /// A window opened after the file left the diff has no refresh to wait for.
  @Test(arguments: [false, true])
  func aFileCommentIsOutdatedInANewWindow(attachedLast: Bool) async throws {
    let first = make()
    let firstObserver = observing(first.0)
    _ = try await commentOnFile(first.0, first.1)
    firstObserver.cancel()

    let (review, original) = make()
    let diff = withTestDependencies {
      DiffViewModel(document: document(adding: [("b.swift", Self.editedText)], after: original), repository: repository)
    }
    if !attachedLast { review.attach(to: diff) }
    let observer = observing(review)
    defer { observer.cancel() }
    await waitUntil { review.threads.count == 1 }
    if attachedLast { review.attach(to: diff) }
    #expect(review.threads.first?.isOutdated == true)
  }

  /// A diff's real view, in a window that is never shown.
  private func show(_ diff: DiffViewModel) -> (DiffScrollView, NSWindow) {
    let scrollView = DiffScrollView(model: diff)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    return (scrollView, window)
  }

  /// A thread that leaves the diff, or returns to it, above the line being read does not move that line.
  @Test func theReaderKeepsTheirPlaceWhenACommentedFileAboveLeavesAndReturns() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let long = Self.content((1...300).map { "let value\($0) = \($0)\n" }.joined())
    diff.replaceDocument(document(adding: [("a.swift", Self.newText), ("long.swift", long)], after: diff))
    review.documentDidChange()
    let thread = try await commentOnFile(review, diff)
    let (scrollView, window) = show(diff)
    defer { withExtendedLifetime(window) {} }
    let view = scrollView.diffView
    func row() throws -> Int {
      let file = try #require(diff.document.files.firstIndex { $0.path == "long.swift" })
      return try #require(diff.document.rowIndex(fileIndex: file, side: .new, line: 150))
    }
    scrollView.scroll(toVisibleTop: view.layout.top(of: try row()) - 100, forCommand: false)
    let place = view.layout.top(of: try row()) - scrollView.visibleTop
    let id = WindowReviewModel.attachmentID(thread)
    #expect(view.attachmentRows[id] == 0)

    diff.replaceDocument(document(adding: [("long.swift", long)], after: diff))
    review.documentDidChange()
    #expect(thread.isOutdated)
    #expect(view.attachmentRows[id] == nil)
    #expect(view.layout.top(of: try row()) - scrollView.visibleTop == place)

    diff.replaceDocument(document(adding: [("a.swift", Self.newText), ("long.swift", long)], after: diff))
    review.documentDidChange()
    #expect(!thread.isOutdated)
    #expect(view.attachmentRows[id] == 0)
    #expect(view.layout.top(of: try row()) - scrollView.visibleTop == place)
  }

  /// The agent renames a file that is not in the base, so the review's diff shows a new file and no rename. The
  /// changes since the round show the rename, and the thread follows it there.
  @Test func aCommentOnANewFileFollowsItsRenameInTheChangesSince() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await commentOnFile(review, diff)
    diff.replaceDocument(document(adding: [("renamed.swift", Self.newText)], after: diff))
    review.documentDidChange()
    #expect(thread.isOutdated)

    let renamed = document(changing: "renamed.swift", from: "a.swift", after: diff)
    let changes = withTestDependencies { DiffViewModel(document: renamed, repository: repository) }
    review.attachChangesSince(changes)
    let (scrollView, window) = show(changes)
    defer { withExtendedLifetime(window) {} }
    #expect(scrollView.diffView.attachmentRows[WindowReviewModel.attachmentID(thread)] == 0)
  }

  /// A file renamed before the round shows in the changes since it under its new path only, with no rename to
  /// follow. The thread keeps its place there before and after they reload.
  @Test func aFileCommentShowsInTheChangesSinceWhenItsFileWasRenamedBeforeTheRound() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    diff.replaceDocument(document(changing: "a.swift", from: "a.swift", after: diff))
    review.documentDidChange()
    let thread = try await commentOnFile(review, diff)
    let changes = withTestDependencies { DiffViewModel(document: diff.document, repository: repository) }
    review.attachChangesSince(changes)
    let (scrollView, window) = show(changes)
    defer { withExtendedLifetime(window) {} }
    let id = WindowReviewModel.attachmentID(thread)

    diff.replaceDocument(document(changing: "renamed.swift", from: "a.swift", after: diff))
    review.documentDidChange()
    #expect(scrollView.diffView.attachmentRows[id] == 0)

    changes.replaceDocument(document(changing: "renamed.swift", from: "renamed.swift", after: changes))
    #expect(scrollView.diffView.attachmentRows[id] == 0)
  }

  /// The changes since a round list a file deleted since then, so its thread stays below its header there.
  @Test func aFileCommentStaysInTheChangesSinceWhenItsFileIsDeleted() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await commentOnFile(review, diff)
    let changes = withTestDependencies { DiffViewModel(document: Self.document, repository: repository) }
    review.attachChangesSince(changes)
    let (scrollView, window) = show(changes)
    defer { withExtendedLifetime(window) {} }

    diff.replaceDocument(document(adding: [("b.swift", Self.editedText)], after: diff))
    review.documentDidChange()
    #expect(thread.isOutdated)
    #expect(scrollView.diffView.attachmentRows[WindowReviewModel.attachmentID(thread)] == 0)
  }
}

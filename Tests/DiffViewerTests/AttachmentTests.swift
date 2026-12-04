import AppKit
import Dependencies
import Foundation
import Git
import Highlighting
import Testing

@testable import DiffViewer

/// Extra space below rows, used by inline threads.
@Suite struct RowLayoutExtraTests {
  @Test func extraSpaceMovesLaterRowsOnly() {
    var layout = RowLayout(document: Fixture.document, metrics: Fixture.metrics)
    layout.setExtra(40, below: 3)

    // Rows up to 3 keep their tops, and row 3 keeps its own height.
    #expect((0...3).map { layout.top(of: $0) } == [0, 30, 44, 54])
    #expect(layout.height(of: 3) == 10)
    #expect(layout.bottom(of: 3) == 64)
    #expect(layout.extraTop(below: 3) == 64)
    #expect(layout.top(of: 4) == 104)
    #expect(layout.height == 262)
    // A point in the extra space belongs to the row above it.
    #expect(layout.row(at: 90) == 3)

    layout.setExtra(10, below: 3)
    #expect(layout.top(of: 4) == 74)
    layout.setExtra(0, below: 3)
    #expect(layout == RowLayout(document: Fixture.document, metrics: Fixture.metrics))
  }

  @Test func extraSpaceAboveTheFirstRow() {
    let layout = RowLayout(document: Fixture.document, metrics: Fixture.metrics, extras: [RowLayout.aboveFirstRow: 50])

    #expect(layout.top(of: 0) == 50)
    #expect(layout.extraTop(below: RowLayout.aboveFirstRow) == 0)
    #expect(layout.height == 272)
    // Above the first file there is still a header to stick: the first one.
    #expect(layout.stickyHeader(atTop: 0)?.fileIndex == 0)
  }

  @Test func incrementalAndWholeUpdatesAgree() {
    var incremental = RowLayout(document: Fixture.document, metrics: Fixture.metrics)
    incremental.setExtra(12, below: RowLayout.aboveFirstRow)
    incremental.setExtra(33, below: 9)
    incremental.setExtra(7, below: 2)
    let whole = RowLayout(
      document: Fixture.document, metrics: Fixture.metrics, extras: [RowLayout.aboveFirstRow: 12, 9: 33, 2: 7])
    #expect(incremental.tops == whole.tops)
  }

  @Test func spansTallerThanTheViewportShowTheirTop() {
    let layout = RowLayout(document: Fixture.document, metrics: Fixture.metrics, extras: [3: 400])
    let target = layout.scrollTarget(
      revealingFrom: 64, to: 464, viewportTop: 0, viewportHeight: 200, topObscured: 30, margin: 10)
    #expect(target == 34)
  }
}

/// Views placed among the rows: where they go, what happens when they grow, and comment requests.
@MainActor
@Suite struct AttachmentViewTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// A fixed-height view that can grow on request.
  final class FakeAttachment: NSView, InlineAttachmentView {
    var height: CGFloat
    var onHeightChange: ((CGFloat) -> Void)?
    private(set) var widths: [CGFloat] = []

    init(height: CGFloat) {
      self.height = height
      super.init(frame: NSRect(x: 0, y: 0, width: 100, height: height))
    }

    required init?(coder: NSCoder) { fatalError() }

    func setWidth(_ width: CGFloat) {
      widths.append(width)
      setFrameSize(NSSize(width: width, height: height))
    }

    func grow(to newHeight: CGFloat) {
      height = newHeight
      setFrameSize(NSSize(width: frame.width, height: newHeight))
      onHeightChange?(newHeight)
    }
  }

  final class Provider: InlineAttachmentProvider {
    var heights: [String: CGFloat] = [:]
    private(set) var made: [String: FakeAttachment] = [:]

    func makeView(for attachment: InlineAttachment, width: CGFloat) -> any InlineAttachmentView {
      let view = FakeAttachment(height: heights[attachment.id] ?? 50)
      made[attachment.id] = view
      return view
    }
  }

  func makeView(_ document: DiffDocument = Fixture.document) -> (DiffViewModel, DiffScrollView, NSWindow, Provider) {
    let long = DiffViewTests.content
    let model = withDependencies {
      $0.diff = DiffClient(document: { _, _, _ in document }, content: { _, request in
        guard let blob = request.file.side(request.side)?.blob,
          let content = Fixture.content(for: blob) ?? (blob == long.id ? long : nil)
        else { throw CancellationError() }
        return content
      })
      $0.highlighter = .preview
    } operation: {
      DiffViewModel(document: document, repository: repository)
    }
    let provider = Provider()
    model.attachmentProvider = provider
    let scrollView = DiffScrollView(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = scrollView
    window.layoutIfNeeded()
    return (model, scrollView, window, provider)
  }

  @Test func attachmentsSitBelowTheirRowAndPushLaterRowsDown() throws {
    let (model, scrollView, _, provider) = makeView()
    let view = scrollView.diffView
    let lineHeight = view.metrics.lineHeight
    let before = view.layout.top(of: 5)

    // a.swift's new line 6 is row 3.
    model.setAttachments([InlineAttachment(id: "t", placement: .line(path: "a.swift", side: .new, line: 6))])

    let attachment = try #require(provider.made["t"])
    let gap = DiffDocumentView.attachmentGap
    #expect(view.attachmentRows["t"] == 3)
    #expect(attachment.frame.minY == view.layout.bottom(of: 3) + gap)
    #expect(view.layout.top(of: 4) == view.layout.bottom(of: 3) + 50 + gap * 2)
    #expect(view.layout.top(of: 5) == before + 50 + gap * 2)
    // A new-side thread sits under the new side's column.
    #expect(attachment.frame.minX > view.columns.side(.new).minX)
    #expect(attachment.frame.maxX <= view.columns.side(.new).maxX)
    #expect(view.layout.height(of: 3) == lineHeight)
  }

  @Test func severalAttachmentsOnARowStackInOrder() throws {
    let (model, scrollView, _, provider) = makeView()
    provider.heights = ["a": 40, "b": 60]
    model.setAttachments([
      InlineAttachment(id: "a", placement: .line(path: "b.swift", side: .new, line: 2)),
      InlineAttachment(id: "b", placement: .line(path: "b.swift", side: .new, line: 2)),
    ])
    let view = scrollView.diffView
    let a = try #require(provider.made["a"])
    let b = try #require(provider.made["b"])
    #expect(b.frame.minY == a.frame.maxY + DiffDocumentView.attachmentGap)
    #expect(view.layout.top(of: 11) == view.layout.bottom(of: 10) + 40 + 60 + DiffDocumentView.attachmentGap * 3)
  }

  @Test func fileAndReviewAttachmentsSpanTheWidth() throws {
    let (model, scrollView, _, provider) = makeView()
    model.setAttachments([
      InlineAttachment(id: "review", placement: .top),
      InlineAttachment(id: "file", placement: .file(path: "b.swift")),
    ])
    let view = scrollView.diffView
    let review = try #require(provider.made["review"])
    let file = try #require(provider.made["file"])

    #expect(review.frame.minY == DiffDocumentView.attachmentGap)
    #expect(view.layout.top(of: 0) == 50 + DiffDocumentView.attachmentGap * 2)
    // A file comment sits below the file's header, row 8.
    #expect(file.frame.minY == view.layout.bottom(of: 8) + DiffDocumentView.attachmentGap)
    #expect(review.frame.width > view.columns.side(.old).width)
  }

  @Test func aHiddenLineUsesItsCollapsedRowAndAMissingFileHidesTheView() throws {
    let (model, scrollView, _, provider) = makeView()
    model.setAttachments([
      InlineAttachment(id: "hidden", placement: .line(path: "a.swift", side: .old, line: 2)),
      InlineAttachment(id: "gone", placement: .line(path: "nowhere.swift", side: .new, line: 1)),
    ])
    let view = scrollView.diffView
    #expect(view.attachmentRows["hidden"] == 1)
    #expect(view.attachmentRows["gone"] == nil)
    #expect(try #require(provider.made["gone"]).isHidden)
  }

  @Test func growingMovesTheRowsBelowAndKeepsTheView() throws {
    let (model, scrollView, _, provider) = makeView()
    model.setAttachments([InlineAttachment(id: "t", placement: .line(path: "a.swift", side: .new, line: 6))])
    let view = scrollView.diffView
    let attachment = try #require(provider.made["t"])
    let before = view.layout.top(of: 4)

    attachment.grow(to: 90)
    #expect(view.layout.top(of: 4) == before + 40)

    // Setting the same attachments again keeps the same view, so focus and text survive.
    model.setAttachments([InlineAttachment(id: "t", placement: .line(path: "a.swift", side: .new, line: 6))])
    #expect(view.attachmentViews["t"] === attachment)
    model.setAttachments([])
    #expect(attachment.superview == nil)
    #expect(view.layout.top(of: 4) == view.layout.bottom(of: 3))
  }

  @Test func growingAboveTheViewportKeepsTheReadersPlace() throws {
    let (model, scrollView, _, provider) = makeView(DiffViewTests.document(lines: 300))
    model.setAttachments([InlineAttachment(id: "t", placement: .top)])
    let view = scrollView.diffView
    let attachment = try #require(provider.made["t"])
    // Scroll so the attachment is above the viewport.
    scrollView.scroll(toVisibleTop: view.layout.top(of: 100), forCommand: false)
    let offset = view.layout.top(of: 100) - scrollView.visibleTop
    #expect(scrollView.visibleTop > 100)

    attachment.grow(to: 120)
    #expect(view.layout.top(of: 100) - scrollView.visibleTop == offset)
  }

  /// A note adds a thread above the first file while the reader is anywhere in the diff (issue #76).
  @Test(arguments: [0, 100]) func aReviewThreadAddedWhileReadingLeavesTheRowsWhereTheyAre(row: Int) {
    let (model, scrollView, _, provider) = makeView(DiffViewTests.document(lines: 300))
    defer { withExtendedLifetime(provider) {} }
    let view = scrollView.diffView
    scrollView.scroll(toVisibleTop: view.layout.top(of: row), forCommand: false)
    let offset = view.layout.top(of: row) - scrollView.visibleTop

    model.setAttachments([InlineAttachment(id: "t", placement: .top)], keepingPlace: true)
    #expect(view.layout.top(of: 0) > 0)
    #expect(view.layout.top(of: row) - scrollView.visibleTop == offset)

    model.setAttachments([], keepingPlace: true)
    #expect(view.layout.top(of: row) - scrollView.visibleTop == offset)
  }

  /// A diff that appears while the reader types, such as the changes since a round, leaves them the keys.
  @Test(arguments: [true, false]) func aNewDiffTakesTheKeysUnlessTextIsBeingTyped(typing: Bool) async {
    let (model, scrollView, window, _) = makeView()
    defer { withExtendedLifetime(model) {} }
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
    window.contentView = content
    content.addSubview(field)
    let added = DiffScrollView(model: scrollView.model)
    field.isEditable = typing
    window.makeFirstResponder(field)
    content.addSubview(added)
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    #expect((window.firstResponder === field) == typing)
  }

  @Test func reviewThreadsThereFromTheStartShowAboveTheFirstFile() {
    let (model, scrollView, _, provider) = makeView(DiffViewTests.document(lines: 300))
    defer { withExtendedLifetime(provider) {} }
    model.setAttachments([InlineAttachment(id: "t", placement: .top)])
    #expect(scrollView.diffView.layout.top(of: 0) > 0)
    #expect(scrollView.visibleTop == 0)
  }

  @Test func shiftCCommentsOnTheReviewAndCOnTheLine() {
    let (model, scrollView, _, _) = makeView()
    var requests: [CommentRequest] = []
    model.commentRequested = { requests.append($0) }
    model.click(row: 3, side: .new)
    scrollView.diffView.insertText("C")
    scrollView.diffView.insertText("c")
    #expect(requests.map(\.target) == [.review, .lines(path: "a.swift", side: .new, lines: 6...6)])

    // A commit's diff takes no comments, and says so at the cursor instead.
    model.commentPolicy = .nothing(reason: "Not here")
    #expect(model.commentOnReview())
    #expect(requests.count == 2)
  }

  @Test func commentRequestsFromTheCursorAndSelections() {
    let (model, _, _, _) = makeView()
    var requests: [CommentRequest] = []
    model.commentRequested = { requests.append($0) }

    // No cursor yet.
    #expect(!model.commentAtCursor())
    model.click(row: 3, side: .new)
    #expect(model.commentAtCursor())
    // A line range with `v`, on the old side: rows 3 and 4 show old lines 6 and 7.
    model.click(row: 3, side: .old)
    model.toggleLineRange()
    model.moveCursor(.down)
    #expect(model.commentAtCursor())
    #expect(!model.isExtendingLines)
    // A selection that runs into the next file is cut at the end of the head's file.
    model.select(.lines(side: .new, from: 9, to: 5))
    #expect(model.commentAtCursor())
    model.commentOnFile(1)

    #expect(
      requests.map(\.target) == [
        .lines(path: "a.swift", side: .new, lines: 6...6),
        .lines(path: "a.swift", side: .old, lines: 6...7),
        .lines(path: "a.swift", side: .new, lines: 7...8),
        .file(path: "b.swift"),
      ])
  }

  @Test func clickingALineNumberRequestsAComment() throws {
    let (model, scrollView, _, _) = makeView()
    var requests: [CommentRequest] = []
    model.commentRequested = { requests.append($0) }
    let view = scrollView.diffView
    // b.swift's line 2 is row 10, on the new side only.
    let column = view.columns.side(.new)
    model.commentOnLine(row: 10, side: .new)
    model.commentOnLine(row: 10, side: .old)

    #expect(requests.map(\.target) == [.lines(path: "b.swift", side: .new, lines: 2...2)])
    #expect(model.cursor == DiffCursor(row: 10, side: .new))
    #expect(view.isInGutter(CGPoint(x: column.minX + 2, y: 0), side: .new))
    #expect(!view.isInGutter(CGPoint(x: column.minX + view.columns.gutterWidth + 1, y: 0), side: .new))
  }
}

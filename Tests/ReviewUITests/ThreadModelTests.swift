import Foundation
import Testing

@testable import ReviewStore
@testable import ReviewUI

@MainActor
@Suite struct ThreadModelTests {
  static let date = Date(timeIntervalSince1970: 1_800_000_000)

  static func thread(
    id: Int64 = 1, scope: CommentScope = .line, status: CommentStatus = .open, round: RoundID? = nil,
    replies: Int = 0
  ) -> ReviewThread {
    let comment = StoreComment(
      id: CommentID(id), reviewID: ReviewID(1), roundID: round, scope: scope,
      path: scope == .review ? nil : "Sources/a.swift", side: scope == .line ? .new : nil,
      startLine: scope == .line ? 3 : nil, endLine: scope == .line ? 5 : nil, body: "Fix this", status: status,
      createdAt: date, updatedAt: date)
    let replies = (0..<replies).map {
      Reply(id: ReplyID(Int64($0 + 1)), commentID: CommentID(id), body: "Done", author: .agent, createdAt: date)
    }
    return ReviewThread(comment: comment, replies: replies)
  }

  @Test func anchorsDescribeWhereTheCommentPoints() {
    #expect(ThreadModel(thread: Self.thread(), actions: nil).anchorDescription == "Sources/a.swift, lines 3\u{2013}5, new")
    #expect(ThreadModel(thread: Self.thread(scope: .file), actions: nil).anchorDescription == "Sources/a.swift")
    #expect(ThreadModel(thread: Self.thread(scope: .review), actions: nil).anchorDescription == "Review")
  }

  @Test func updatesKeepWhatTheReaderIsTyping() {
    let model = ThreadModel(thread: Self.thread(round: RoundID(1)), actions: nil)
    model.replyDraft = "half"
    model.update(Self.thread(status: .addressed, round: RoundID(1), replies: 1))

    #expect(model.replyDraft == "half")
    #expect(model.thread.replies.count == 1)
    #expect(model.comment.status == .addressed)
    #expect(!model.isCollapsed)
  }

  @Test func resolvedThreadsStartCollapsedAndCollapseWhenResolved() {
    #expect(ThreadModel(thread: Self.thread(status: .resolved), actions: nil).isCollapsed)
    let model = ThreadModel(thread: Self.thread(), actions: nil)
    model.update(Self.thread(status: .resolved))
    #expect(model.isCollapsed)
    // The reader may expand it again; a later unrelated update leaves it expanded.
    model.toggleCollapsed()
    model.update(Self.thread(status: .resolved, replies: 1))
    #expect(!model.isCollapsed)
    model.update(Self.thread(status: .open, replies: 1))
    #expect(!model.isCollapsed)
  }

  @Test func onlySentUnresolvedThreadsTakeReplies() {
    #expect(!ThreadModel(thread: Self.thread(), actions: nil).canReply)
    #expect(ThreadModel(thread: Self.thread(round: RoundID(1)), actions: nil).canReply)
    #expect(!ThreadModel(thread: Self.thread(status: .resolved, round: RoundID(1)), actions: nil).canReply)
  }

  @Test func composersNeedText() {
    let composer = ComposerModel(target: .lines(path: "a", side: .old, lines: 2...4), actions: nil)
    #expect(composer.title == "Comment on a, lines 2\u{2013}4, old")
    #expect(!composer.canSubmit)
    composer.text = "  \n"
    #expect(!composer.canSubmit)
    composer.text = "Why?"
    #expect(composer.canSubmit)
  }
}

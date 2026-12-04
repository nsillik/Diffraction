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

  /// The latest activity is first in each section, and the sections keep their order (issue #73).
  @Test func theInspectorListsTheLatestActivityFirst() {
    func thread(_ id: Int64, _ status: CommentStatus, repliedAt: TimeInterval? = nil, statusAt: TimeInterval? = nil)
      -> ThreadModel
    {
      var thread = Self.thread(id: id, status: status, round: RoundID(1))
      thread.comment.statusChangedAt = statusAt.map { Self.date.addingTimeInterval($0) }
      if let repliedAt {
        thread.replies = [
          Reply(
            id: ReplyID(id), commentID: CommentID(id), body: "Done", author: .agent,
            createdAt: Self.date.addingTimeInterval(repliedAt))
        ]
      }
      return ThreadModel(thread: thread, actions: nil)
    }
    let threads = [
      thread(1, .open, repliedAt: 50), thread(2, .resolved, statusAt: 10), thread(3, .open), thread(4, .addressed),
      thread(5, .open, statusAt: 90), thread(6, .resolved, statusAt: 20), thread(7, .open),
    ]

    let sections = ReviewInspector.sections(threads)
    #expect(sections.map(\.status) == [.open, .addressed, .resolved])
    // Threads with the same activity time are newest first too.
    #expect(sections.map { $0.threads.map(\.id.rawValue) } == [[5, 1, 7, 3], [4], [6, 2]])

    // A thread open in the inspector keeps its section and its place until it is closed.
    let placements = ReviewInspector.placements(of: threads, from: [:], keeping: [])
    var replied = threads[2].thread
    replied.replies = [
      Reply(
        id: ReplyID(9), commentID: CommentID(3), body: "Done", author: .agent,
        createdAt: Self.date.addingTimeInterval(200))
    ]
    threads[2].update(replied)
    func openSection(keeping opened: Set<CommentID>) -> [Int64]? {
      let next = ReviewInspector.placements(of: threads, from: placements, keeping: opened)
      return ReviewInspector.sections(threads, placements: next).first?.threads.map(\.id.rawValue)
    }
    #expect(openSection(keeping: [CommentID(3)]) == [5, 1, 7, 3])
    #expect(openSection(keeping: []) == [3, 5, 1, 7])
    replied.comment.status = .addressed
    threads[2].update(replied)
    #expect(openSection(keeping: [CommentID(3)]) == [5, 1, 7, 3])
    #expect(openSection(keeping: []) == [5, 1, 7])

    // An approval resolves threads together. The one last written in is first.
    let approved = [thread(1, .resolved, repliedAt: 50, statusAt: 90), thread(2, .resolved, statusAt: 90)]
    #expect(ReviewInspector.sections(approved).first?.threads.map(\.id.rawValue) == [1, 2])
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

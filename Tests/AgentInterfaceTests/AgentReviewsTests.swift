import Dependencies
import DependenciesTestSupport
import Foundation
import Testing

@testable import AgentInterface
@testable import Git
@testable import ReviewStore

/// The review service the MCP tools and the CLI share, against a real repository and store.
@Suite(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)), .timeLimit(.minutes(1)))
final class AgentReviewsTests {
  let root: URL
  let repositoryPath: String
  let git: Git
  let store: ReviewStore

  static let original = (1...12).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n"

  init() async throws {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AgentReviewsTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let resolved = try #require(realpath(base.path, nil))
    root = URL(fileURLWithPath: String(cString: resolved))
    free(resolved)
    repositoryPath = root.appendingPathComponent("repo").path
    try FileManager.default.createDirectory(atPath: repositoryPath, withIntermediateDirectories: true)
    git = Git(
      executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin",
      additionalEnvironment: [
        "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
      ],
      lfsPointerFilter: nil)
    store = try ReviewStore.open(at: StoreLocation(directory: root.appendingPathComponent("store")), role: .app)
    _ = try await git.output(["init", "-q", "-b", "main"], in: repositoryPath)
    try write("Cart.swift", Self.original)
    _ = try await git.output(["add", "-A"], in: repositoryPath)
    _ = try await git.output(["commit", "-q", "-m", "init"], in: repositoryPath)
    // The agent's change: line 6 edited.
    try write("Cart.swift", Self.original.replacingOccurrences(of: "let value6 = 6", with: "let value6 = 600"))
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: repositoryPath).appendingPathComponent(path))
  }

  func reviews(session: String? = "session-1") -> AgentReviews {
    AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: repositoryPath,
      participant: .agent(session: session))
  }

  /// A sent review with a line comment on new line 6 and a review comment, plus a draft.
  func sentReview() async throws -> (Review, line: StoreComment, whole: StoreComment, draft: StoreComment) {
    let repository = try await git.locateRepository(at: repositoryPath)
    let head = try #require(repository.head.commit)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(head))
    let bytes = Array(try Data(contentsOf: URL(fileURLWithPath: repositoryPath + "/Cart.swift")))
    let content = FileContent(id: GitHash.blobID(bytes), decoding: bytes)
    let line = try await store.addComment(
      .lines(path: "Cart.swift", side: .new, lines: 6...6, content: content), body: "Why **600**?", to: review)
    let whole = try await store.addComment(.review, body: "Run the tests.", to: review)
    _ = try await store.send(review.id, headCommit: head)
    let draft = try await store.addComment(.review, body: "Not sent yet.", to: review)
    return (review, line, whole, draft)
  }

  @Test func showReviewFindsThisWorktreesReviewAndPicksItUp() async throws {
    let (review, line, whole, draft) = try await sentReview()
    let report = try await reviews().showReview(nil)

    #expect(report.id == review.id.description)
    #expect(report.open == [line.id.description, whole.id.description])
    #expect(!report.threads.contains { $0.id == draft.id.description })
    #expect(try await store.rounds(of: review.id).first?.pickedUpBy == "session-1")

    let thread = try #require(report.threads.first)
    #expect(thread.codeNow == CodeNow(status: "unchanged", lines: LineSpan(6...6)))
    #expect(thread.quotedLines == ["let value6 = 600"])
    let context = try #require(thread.diffContext)
    #expect(context.contains(DiffLine(marker: "-", old: 6, new: nil, text: "let value6 = 6", commented: false)))
    #expect(context.contains(DiffLine(marker: "+", old: nil, new: 6, text: "let value6 = 600", commented: true)))
    #expect(context.contains { $0.marker == " " && $0.new == 3 })

    let markdown = Render.review(report)
    #expect(markdown.contains("## \(line.id) · `Cart.swift` line 6 (new side) · open"))
    #expect(markdown.contains("> Why **600**?"))
    #expect(markdown.contains("+      6 \u{25B6} let value6 = 600"))
    #expect(!markdown.contains("Not sent yet."))
  }

  @Test func aThreadFollowsTheAgentsEdits() async throws {
    let (_, line, _, _) = try await sentReview()
    // The agent inserts two lines at the top.
    let edited = "// A\n// B\n" + Self.original.replacingOccurrences(of: "let value6 = 6", with: "let value6 = 600")
    try write("Cart.swift", edited)

    let thread = try await reviews().showThread(line.id)
    #expect(thread.codeNow == CodeNow(status: "unchanged", lines: LineSpan(8...8)))
    #expect(Render.thread(thread).contains("unchanged and is now at line 8"))

    // The agent deletes the line.
    try write("Cart.swift", Self.original.replacingOccurrences(of: "let value6 = 6\n", with: ""))
    let gone = try await reviews().showThread(line.id)
    #expect(gone.codeNow?.status == "outdated")
    #expect(gone.diffContext == nil)
    #expect(Render.thread(gone).contains("6  let value6 = 600"))
  }

  /// The agent commits its change: the review still compares against its pinned base.
  @Test func anAgentsCommitChangesNothing() async throws {
    let (_, line, _, _) = try await sentReview()
    _ = try await git.output(["commit", "-qam", "agent"], in: repositoryPath)
    let thread = try await reviews().showThread(line.id)
    #expect(thread.codeNow == CodeNow(status: "unchanged", lines: LineSpan(6...6)))
    #expect(thread.diffContext?.contains { $0.marker == "+" && $0.new == 6 } == true)
  }

  @Test func repliesAndStatusChanges() async throws {
    let (review, line, whole, _) = try await sentReview()
    let agent = reviews()

    let replied = try await agent.reply(to: line.id, body: "Because the spec says so.", addressed: false)
    #expect(replied.updated == [WriteReport.Entry(id: line.id.description, status: "open")])
    #expect(replied.stillOpen == [line.id.description, whole.id.description])

    let marked = try await agent.markAddressed([line.id, whole.id])
    #expect(marked.stillOpen.isEmpty)
    #expect(Render.write(marked, verb: "Marked addressed:") == "Marked addressed: \(line.id) (addressed), \(whole.id) (addressed). No comments in \(review.id) are still open.")
    let thread = try await store.thread(line.id)
    #expect(thread.replies.first?.authorSession == "session-1")
    #expect(thread.replies.first?.author == .agent)
  }

  @Test func mistakesNameTheNextStep() async throws {
    let (_, _, _, draft) = try await sentReview()
    let agent = reviews()

    await #expect(throws: AgentError.unknownComment(draft.id)) { try await agent.showThread(draft.id) }
    await #expect(throws: AgentError.unknownComment(CommentID(99))) {
      try await agent.reply(to: CommentID(99), body: "x", addressed: true)
    }
    #expect(AgentError.unknownComment(CommentID(99)).errorDescription?.contains("call show_review") == true)

    let tools = ReviewTools(reviews: agent)
    let bad = await tools.call("reply", arguments: ["comment_id": "x9", "body": "Done"])
    #expect(bad.isError)
    #expect(bad.text.contains("Comment ids look like"))
    let empty = await tools.call("mark_addressed", arguments: ["comment_ids": []])
    #expect(empty.isError)
  }

  @Test func withNoSentReviewTheAgentIsToldToWait() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(try #require(repository.head.commit)))
    _ = try await store.addComment(.review, body: "Draft only.", to: review)

    await #expect(throws: AgentError.self) { try await reviews().showReview(nil) }
    await #expect(throws: AgentError.nothingSent(review.id)) { try await reviews().showReview(review.id) }
  }

  @Test func listingCountsEachReview() async throws {
    let (review, _, _, _) = try await sentReview()
    let summaries = try await reviews().listReviews(all: false)
    #expect(summaries.map(\.id) == [review.id.description])
    #expect(summaries.first?.open == 2)
    #expect(summaries.first?.drafts == 1)
    #expect(Render.list(summaries).contains("2 open, 1 draft"))
  }

  @Test func theCommandsPrintAndExit() async throws {
    let (_, line, _, _) = try await sentReview()
    let agent = reviews()

    let shown = await agent.run(.showThread(line.id, json: true)) { "" }
    #expect(shown.exitCode == 0)
    #expect(shown.output.contains("\"code_now\""))
    let replied = await agent.run(.reply(line.id, body: nil, addressed: true)) { "From standard input.\n" }
    #expect(replied.exitCode == 0)
    #expect(try await store.thread(line.id).replies.last?.body == "From standard input.\n")
    let missing = await agent.run(.showThread(CommentID(99), json: false)) { "" }
    #expect(missing.exitCode == 1)
    #expect(missing.error?.contains("c99") == true)
  }
}

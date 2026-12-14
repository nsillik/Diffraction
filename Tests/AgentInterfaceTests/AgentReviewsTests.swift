import Dependencies
import DependenciesTestSupport
import Foundation
import Synchronization
import Testing

@testable import AgentInterface
@testable import Git
@testable import ReviewStore

/// The review service the MCP tools and the CLI share, against a real repository and store.
@Suite(.dependency(\.date.now, Date(timeIntervalSince1970: 1_800_000_000)), .timeLimit(.minutes(1)))
final class AgentReviewsTests {
  let temporary: TemporaryStore
  let root: URL
  let repositoryPath: String
  let git: Git
  var store: ReviewStore { temporary.store }

  static let original = (1...12).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n"

  init() async throws {
    temporary = try TemporaryStore("AgentReviewsTests")
    root = temporary.directory.root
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
    _ = try await git.output(["init", "-q", "-b", "main"], in: repositoryPath)
    try write("Cart.swift", Self.original)
    _ = try await git.output(["add", "-A"], in: repositoryPath)
    _ = try await git.output(["commit", "-q", "-m", "init"], in: repositoryPath)
    // The agent's change: line 6 edited.
    try write("Cart.swift", Self.original.replacingOccurrences(of: "let value6 = 6", with: "let value6 = 600"))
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

  /// Session discovery used to fall between reading the threads and acknowledging the latest send.
  /// Finish a send at that exact point so a stale report fails without relying on a scheduling race.
  @Test(arguments: [false, true])
  func pickupIncludesTheSendDuringSessionDiscovery(singleThread: Bool) async throws {
    let (review, _, whole, draft) = try await sentReview()
    let reader = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: nil, workingDirectory: repositoryPath,
      participant: .agent(session: nil),
      findSession: { [store] in
        let finished = DispatchSemaphore(value: 0)
        Task {
          defer { finished.signal() }
          do {
            _ = try await store.reply(to: whole.id, body: "Also run lint.", by: .user)
            _ = try await store.send(review.id, headCommit: nil)
            _ = try await store.markReviewed(review.id, headCommit: nil)
          } catch {
            Issue.record(error)
          }
        }
        if finished.wait(timeout: .now() + 10) == .timedOut {
          Issue.record("Timed out sending the follow-up during session discovery.")
        }
        return SessionEnvironment(id: "reader")
      })

    if singleThread {
      let thread = try await reader.showThread(whole.id)
      #expect(thread.replies.last?.body == "Also run lint.")
    } else {
      let report = try await reader.showReview(review.id)
      #expect(report.round == 2)
      #expect(report.checkpointRound == 3)
      #expect(report.open.contains(draft.id.description))
      #expect(report.threads.first { $0.id == whole.id.description }?.replies.last?.body == "Also run lint.")
    }
    let rounds = try await store.rounds(of: review.id)
    #expect(rounds.filter { $0.pickedUpAt != nil }.map(\.number) == [2])
    #expect(rounds.latestSent?.pickedUpBy == "reader")
  }

  /// The first session to read an untied review becomes its target, with the socket Claude Code exported.
  @Test func theFirstReaderTiesTheReviewWithItsSocket() async throws {
    let (review, _, _, _) = try await sentReview()
    let reader = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: repositoryPath,
      participant: .agent(session: "session-1"),
      session: SessionEnvironment(environment: [
        "CLAUDE_CODE_SESSION_ID": "session-1", "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/cc-socks/9.sock",
      ]))
    _ = try await reader.showReview(nil)
    let tied = try await store.review(review.id)
    #expect(tied.agentSession == "session-1")
    #expect(tied.agentTie == .reader)
    #expect(try await store.agentSession("session-1")?.socketPath == "/tmp/cc-socks/9.sock")

    // A later reader does not take it over.
    _ = try await reviews(session: "session-2").showReview(review.id)
    #expect(try await store.review(review.id).agentSession == "session-1")
  }

  /// The MCP server started by a Codex session finds the session when it is used, since Codex gives the server
  /// no variables. The first read ties the review to it, and replies name it.
  @Test func aServerFindsTheCodexSessionThatStartedIt() async throws {
    let (review, line, _, _) = try await sentReview()
    let codex = SessionEnvironment(agent: .codex, id: "01a24d36-2633", configDirectory: "/work/codex-home")
    let finds = LockIsolatedCount()
    let reader = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: repositoryPath,
      participant: .agent(session: nil), findSession: { finds.increment(); return codex })
    _ = try await reader.showReview(nil)
    let tied = try await store.review(review.id)
    #expect(tied.agentSession == "01a24d36-2633")
    #expect(tied.agentTie == .reader)
    #expect(try await store.agentSession("01a24d36-2633")?.agent == .codex)
    #expect(try await store.rounds(of: review.id).first?.pickedUpBy == "01a24d36-2633")

    _ = try await reader.reply(to: line.id, body: "Done.", addressed: true)
    let thread = try await store.thread(line.id)
    #expect(thread.replies.last?.authorSession == "01a24d36-2633")
    #expect(finds.value >= 2)
  }

  /// A session id that could not be real is never recorded or tied.
  @Test func anImplausibleSessionIDIsNotRecorded() async throws {
    let (review, _, _, _) = try await sentReview()
    _ = try await reviews(session: "bad id").showReview(review.id)
    #expect(try await store.review(review.id).agentSession == nil)
    #expect(try await store.agentSession("bad id") == nil)
  }

  /// A session the server was started with wins over finding one.
  @Test func aKnownSessionIsNotLookedFor() async throws {
    let (review, _, _, _) = try await sentReview()
    let reader = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: repositoryPath,
      participant: .agent(session: "session-1"), session: SessionEnvironment(id: "session-1"),
      findSession: {
        Issue.record("A known session was looked for.")
        return nil
      })
    _ = try await reader.showReview(nil)
    #expect(try await store.review(review.id).agentSession == "session-1")
  }

  /// A comment follows its file through a rename, as the app does.
  @Test func aThreadFollowsItsFileThroughARename() async throws {
    let (_, line, _, _) = try await sentReview()
    _ = try await git.output(["mv", "Cart.swift", "Basket.swift"], in: repositoryPath)

    let thread = try await reviews().showThread(line.id)
    #expect(thread.codeNow == CodeNow(status: "unchanged", lines: LineSpan(6...6), path: "Basket.swift"))
    #expect(Render.thread(thread).contains("The file is now Basket.swift."))
  }

  /// Rule 5: a block the agent moved to another file is followed there.
  @Test func aThreadFollowsABlockMovedToAnotherFile() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let head = try #require(repository.head.commit)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(head))
    let bytes = Array(Self.original.utf8)
    let comment = try await store.addComment(
      .lines(path: "Cart.swift", side: .new, lines: 6...9, content: FileContent(id: GitHash.blobID(bytes), decoding: bytes)),
      body: "Move these to their own file.", to: review)
    _ = try await store.send(review.id, headCommit: head)

    // The agent moves lines 6 to 9 into a new file.
    let lines = Self.original.split(separator: "\n").map(String.init)
    try write("Cart.swift", (Array(lines[0..<5]) + Array(lines[9...])).joined(separator: "\n") + "\n")
    try write("Values.swift", "// Values\n" + lines[5...8].joined(separator: "\n") + "\n")

    let thread = try await reviews().showThread(comment.id)
    #expect(thread.codeNow == CodeNow(status: "moved", lines: LineSpan(2...5), path: "Values.swift"))
    #expect(Render.thread(thread).contains("It is now in Values.swift at lines 2"))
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

  @Test func markAddressedRejectsMixedReviewsWithoutChangingEither() async throws {
    let (_, line, whole, _) = try await sentReview()
    let repository = try await git.locateRepository(at: repositoryPath)
    let head = try #require(repository.head.commit)
    let staged = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .staged), base: ObjectID(head))
    let other = try await store.addComment(.review, body: "Check staged changes.", to: staged)
    _ = try await store.send(staged.id, headCommit: head)

    let ids = [line.id, other.id, whole.id]
    await #expect(throws: AgentError.notAllowed("Mark comments addressed one review at a time.")) {
      try await reviews().markAddressed(ids)
    }
    for id in ids {
      #expect(try await store.comment(id).status == .open)
    }

    let updated = try await store.setStatus(.resolved, of: ids, by: .user)
    #expect(updated.map(\.status) == [.resolved, .resolved, .resolved])
  }

  @Test func mistakesNameTheNextStep() async throws {
    let (review, _, _, draft) = try await sentReview()
    let agent = reviews()

    await #expect(throws: AgentError.unknownComment(draft.id)) { try await agent.showThread(draft.id) }
    #expect(try await store.review(review.id).agentTie == nil)
    #expect(try await store.rounds(of: review.id).latestSent?.pickedUpAt == nil)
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

  /// A sibling worktree's review belongs to another agent: without an id, it is never taken.
  @Test func anotherWorktreesReviewIsNotTaken() async throws {
    let (review, line, _, _) = try await sentReview()
    let sibling = root.appendingPathComponent("sibling").path
    _ = try await git.output(["worktree", "add", "-q", "-b", "other", sibling], in: repositoryPath)
    let elsewhere = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: sibling,
      participant: .agent(session: "other-agent"))

    await #expect(throws: AgentError.self) { try await elsewhere.showReview(nil) }
    let error = await #expect(throws: AgentError.self) { try await elsewhere.showReview(nil) }
    #expect(error?.errorDescription?.contains("\(review.id)") == true)
    #expect(try await store.rounds(of: review.id).first?.pickedUpBy == nil)
    // Asked by id, as when the user points the agent at it, it reads.
    #expect(try await elsewhere.showReview(review.id).threads.first?.id == line.id.description)

    // Outside any repository, there is no worktree, so nothing is taken either.
    let nowhere = AgentReviews(
      connection: ReviewStoreConnection(store: store), git: git, workingDirectory: root.path, participant: .agent(session: nil))
    await #expect(throws: AgentError.self) { try await nowhere.showReview(nil) }
  }

  @Test func repliesAreCapped() async throws {
    let (_, line, _, _) = try await sentReview()
    let long = String(repeating: "x", count: ReviewStore.maximumBodyBytes + 1)
    await #expect(throws: AgentError.bodyTooLong(limit: ReviewStore.maximumBodyBytes)) {
      try await reviews().reply(to: line.id, body: long, addressed: true)
    }
    #expect(try await store.thread(line.id).replies.isEmpty)
  }

  @Test func idsAreReadAsTextOrNumbersAndBadOnesNamed() async throws {
    let (_, line, whole, _) = try await sentReview()
    let tools = ReviewTools(reviews: reviews())
    let numeric = await tools.call("reply", arguments: ["comment_id": .int(line.id.rawValue), "body": "Done"])
    #expect(!numeric.isError)
    let mixed = await tools.call("mark_addressed", arguments: ["comment_ids": [.string(whole.id.description), true]])
    #expect(mixed.isError)
    #expect(mixed.text.contains("true is not a comment id"))
    #expect(try await store.comment(whole.id).status == .open)
  }

  @Test func withNoSentReviewTheAgentIsToldToWait() async throws {
    let repository = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repository, comparison: .workingTree), base: ObjectID(try #require(repository.head.commit)))
    _ = try await store.addComment(.review, body: "Draft only.", to: review)

    await #expect(throws: AgentError.self) { try await reviews().showReview(nil) }
    await #expect(throws: AgentError.nothingSent(review.id)) { try await reviews().showReview(review.id) }
    #expect(try await store.review(review.id).agentTie == nil)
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

/// Counts calls from any thread.
final class LockIsolatedCount: Sendable {
  private let count = Mutex(0)
  func increment() { count.withLock { $0 += 1 } }
  var value: Int { count.withLock { $0 } }
}

extension AgentReviewsTests {
  @Test func agentStartsAReviewBeforeTheUserHasCommented() async throws {
    let agent = reviews()
    let tools = ReviewTools(reviews: agent)
    let post = await tools.call("create_comment", arguments: ["body": "Should we **round** the price?"])
    #expect(!post.isError)
    let review = try #require(try await store.reviews().first)
    let thread = try #require(try await store.threads(in: review.id, includingDrafts: false).first)
    #expect(post.text.contains("\(thread.id) in \(review.id)"))
    #expect(thread.comment.author == .agent)
    #expect(thread.comment.authorSession == "session-1")
    #expect(thread.comment.scope == .review)
    #expect(!thread.comment.isDraft && thread.awaitingUser)
    #expect(thread.replies.isEmpty)
    #expect(try await store.rounds(of: review.id).isEmpty)
    let summary = try #require(try await agent.listReviews(all: false).first)
    #expect(summary.open == 0 && summary.awaitingUser == 1 && summary.drafts == 0)
    let report = try await agent.showReview(review.id)
    #expect(report.open.isEmpty)
    #expect(report.threads.first?.author == "agent")
    #expect(report.threads.first?.status == "awaiting_user")
    #expect(Render.review(report).contains("**Agent comment:**"))
    #expect(!Render.review(report).contains("For each open comment"))
    #expect(try await store.rounds(of: review.id).isEmpty)

    _ = try await store.reply(to: thread.id, body: "Round to cents.", by: .user)
    #expect(try await store.comment(thread.id).hasUnsentFollowUp)
    _ = try await store.send(review.id, headCommit: nil)
    let followUp = try await agent.showReview(nil)
    #expect(followUp.open == [thread.id.description])
    #expect(followUp.threads.first?.latestFrom == "user")
    #expect(try await store.comment(thread.id).roundID == nil)
    #expect(try await agent.reply(to: thread.id, body: "Done", addressed: true).stillOpen.isEmpty)
  }

  @Test func agentFileAndLineCommentsPreserveUserDraftsAndRounds() async throws {
    let (review, line, whole, draft) = try await sentReview()
    let agent = reviews()
    let tools = ReviewTools(reviews: agent)
    let result = await tools.call("create_comment", arguments: [
      "review_id": .string(review.id.description), "body": "Original total", "path": "Cart.swift",
      "line": 5, "end_line": 6, "side": "old",
    ])
    #expect(!result.isError)
    let file = try AgentCommand.parse(["comment", "--file", "Cart.swift", "--json", "-"])
    let posted = await agent.run(file) { "Check this file." }
    #expect(posted.exitCode == 0)
    let output = try JSONDecoder().decode(JSON.self, from: Data(posted.output.utf8))
    #expect(output["review_id"]?.string == review.id.description)
    let fileID = try #require(output["comment_id"]?.string.flatMap { CommentID(text: $0) })
    #expect(try await store.comment(fileID).scope == .file)
    #expect(try await store.comment(fileID).body == "Check this file.")
    let rounds = try await store.rounds(of: review.id)
    #expect(rounds.count == 1 && rounds.first?.pickedUpAt == nil)
    #expect(try await store.comment(draft.id).isDraft)
    let report = try await agent.showReview(review.id)
    #expect(report.threads.count == 4)
    #expect(report.open == [line.id.description, whole.id.description])
    let old = try #require(report.threads.first { $0.side == "old" })
    #expect(old.quotedLines == ["let value5 = 5", "let value6 = 6"])
    #expect(old.codeNow?.status == "unchanged")
    #expect(try await agent.markAddressed([line.id]).stillOpen == [whole.id.description])
  }

  @Test func lineCommentsUseTheSelectedDiffAndKeepTheOriginalQuote() async throws {
    _ = try await git.output(["add", "Cart.swift"], in: repositoryPath)
    try write("Cart.swift", Self.original.replacingOccurrences(of: "value6 = 6", with: "value6 = 900"))
    let repo = try await git.locateRepository(at: repositoryPath)
    let review = try await store.startReview(
      for: ReviewKey(repository: repo, comparison: .staged), base: ObjectID(try #require(repo.head.commit)))
    let command = try AgentCommand.parse([
      "comment", "--review", review.id.description, "--file", "Cart.swift", "--line", "6", "Why this amount?",
    ])
    let result = await reviews().run(command) { "" }
    #expect(result.exitCode == 0)
    let thread = try #require(try await store.threads(in: review.id, includingDrafts: false).first)
    #expect(thread.comment.quotedLines == "let value6 = 600")
    #expect(thread.comment.side == .new)
    _ = try await git.output(["add", "Cart.swift"], in: repositoryPath)
    let reported = try await reviews().showThread(thread.id)
    #expect(reported.quotedLines == ["let value6 = 600"])
    #expect(reported.codeNow?.status != "unchanged")
  }

  @Test func malformedTargetsNeverStartAReview() async throws {
    let tools = ReviewTools(reviews: reviews())
    let inputs: [[String: JSON]] = [
      ["line": 1], ["path": "Cart.swift", "line": 0], ["path": "Cart.swift", "line": 99],
      ["path": "Cart.swift", "line": 3, "end_line": 2], ["path": "Cart.swift", "side": "old"],
      ["path": "Cart.swift", "line": "6"], ["path": "Cart.swift", "line": 1, "side": "base"],
      ["path": "../Cart.swift"], ["path": "absent"], ["review_id": 4], ["review_id": "r404"],
      ["body": " "], ["body": .string(String(repeating: "x", count: ReviewStore.maximumBodyBytes + 1))],
      ["file": "typo"],
    ]
    for input in inputs {
      let result = await tools.call("create_comment", arguments: input.merging(["body": "note"]) { first, _ in first })
      #expect(result.isError)
    }
    #expect(try await store.reviews().isEmpty)
    for words in [["--line", "2"], ["--file", "a", "--line", "x"], ["--review", "oops"], ["--side", "new"], ["--file", "a", "--file", "b"]] {
      #expect(throws: AgentCommandError.self) { try AgentCommand.parse(["comment"] + words + ["note"]) }
    }
  }

  @Test func closedReviewRejectsNewThreads() async throws {
    let (review, _, _, _) = try await sentReview()
    try await store.closeReview(review.id)
    let result = await ReviewTools(reviews: reviews()).call("create_comment", arguments: [
      "review_id": .string(review.id.description), "body": "Late question",
    ])
    #expect(result.isError && result.text.contains("closed"))
    await #expect(throws: StoreError.self) {
      try await store.addComment(.review, body: "Late question", to: review, by: .agent(session: nil))
    }
    #expect(try await store.threads(in: review.id, includingDrafts: true).count == 3)
  }
}

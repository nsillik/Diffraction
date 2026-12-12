import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import Highlighting
import Observation
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// The window's review: composers, saving comments, threads from the store, and their placement in the diff.
@MainActor
@Suite(.timeLimit(.minutes(1)))
final class WindowReviewModelTests {
  let folder: URL
  let store: ReviewStore
  let repository = Repository(
    topLevel: "/project", gitDirectory: "/project/.git", commonDirectory: "/project/.git",
    head: .branch("main", commit: nil), disablesFSMonitor: true)
  static let base = ObjectID(String(repeating: "a", count: 40))
  static let newText = content("let total = 1\nlet tax = 2\nlet rate = 3\n")
  /// The same file after the agent inserts two lines above.
  static let editedText = content("// one\n// another\nlet total = 1\nlet tax = 2\nlet rate = 3\n")
  /// The same file after the agent deletes the commented line.
  static let withoutTax = content("let total = 1\nlet rate = 3\n")

  init() throws {
    folder = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("WindowReviewModelTests-\(UUID().uuidString)", isDirectory: true)
    store = try ReviewStore.open(at: StoreLocation(directory: folder), role: .app)
  }

  deinit {
    try? FileManager.default.removeItem(at: folder)
  }

  static func content(_ text: String) -> FileContent {
    let bytes = Array(text.utf8)
    return FileContent(id: GitHash.blobID(bytes), decoding: bytes)
  }

  /// One added file, `a.swift`, with three lines.
  static var document: DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(base), head: .workingTree))
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "a.swift", mode: .regular, blob: newText.id, lineCount: 3),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, lines: [.added, .added, .added])])
    return builder.build()
  }

  /// Fake agent sessions. No test lists or messages a real one.
  let sessions = FakeSessions()
  let clock = TestClock()
  /// Snapshot requests, recorded instead of written.
  let snapshotRequests = LockIsolated<[SnapshotRequest]>([])
  /// Set to make the next snapshots fail.
  let snapshotFailure = LockIsolated<(any Error)?>(nil)
  /// More texts the fake diff client serves, by blob id.
  let extraTexts = LockIsolated<[ObjectID: FileContent]>([:])
  /// Changes-since requests, answered with ``changesSinceDocument`` or ``changesSinceFailure``.
  let changesSinceRequests = LockIsolated<[ChangesSinceRequest]>([])
  let changesSinceFailure = LockIsolated<(any Error)?>(nil)
  let changesSinceNotCompared = LockIsolated<[String]>([])
  /// Set to make comparisons wait until they are cancelled. Each one says when it starts and when it stops.
  let changesSinceHangs = LockIsolated(false)
  let changesSinceStarted = AsyncStream.makeStream(of: Void.self)
  let changesSinceCancelled = AsyncStream.makeStream(of: Void.self)
  /// Holds reads of one blob by the fake diff client, when set.
  let readGate = LockIsolated<ReadGate?>(nil)
  /// What the fake base-move client finds (issue #60).
  let movedBase = LockIsolated<MovedBase?>(nil)
  nonisolated static let snapshotTree = ObjectID(String(repeating: "c", count: 40))

  /// A review model and its diff, with the store and a fixed clock.
  func make(
    at seconds: TimeInterval = 1_800_000_000, document: DiffDocument = WindowReviewModelTests.document
  ) -> (WindowReviewModel, DiffViewModel) {
    return withTestDependencies(at: seconds) {
      let diff = DiffViewModel(document: document, repository: repository)
      let review = WindowReviewModel(key: ReviewKey(repository: repository, comparison: document.comparison.comparison))
      review.pushRoot = nil
      review.allowsUntestedVersions = { false }
      review.attach(to: diff)
      return (review, diff)
    }
  }

  /// Runs `operation` with the store, the fixed clock, and fake clients, as ``make(at:document:)`` does.
  func withTestDependencies<R>(at seconds: TimeInterval = 1_800_000_000, _ operation: () -> R) -> R {
    let document = Self.document
    let texts = [Self.newText.id: Self.newText, Self.editedText.id: Self.editedText, Self.withoutTax.id: Self.withoutTax]
    return withDependencies {
      $0.reviewStore = ReviewStoreConnection(store: store)
      $0.date.now = Date(timeIntervalSince1970: seconds)
      $0.diff = DiffClient(
        document: { _, _, _ in document },
        content: { [extraTexts, readGate] _, request in
          guard let blob = request.file.side(request.side)?.blob, let text = texts[blob] ?? extraTexts.value[blob] else {
            throw CancellationError()
          }
          if let gate = readGate.value { await gate.hold(blob) }
          return text
        })
      $0.highlighter = .preview
      $0.agentSessions = sessions.client
      $0.changesSince = ChangesSinceClient {
        [changesSinceRequests, changesSinceFailure, changesSinceNotCompared, changesSinceHangs, changesSinceStarted,
          changesSinceCancelled] request in
        changesSinceRequests.withValue { $0.append(request) }
        if changesSinceHangs.value {
          changesSinceStarted.continuation.yield()
          // A stream that never yields ends when the task is cancelled.
          let (never, continuation) = AsyncStream.makeStream(of: Void.self)
          for await _ in never {}
          withExtendedLifetime(continuation) {}
          changesSinceCancelled.continuation.yield()
          throw CancellationError()
        }
        if let failure = changesSinceFailure.value { throw failure }
        var repository = request.current.repository
        repository.objectDirectories = [request.current.objectDirectory.path]
        return ChangesSince(
          document: request.current.document, repository: repository, notCompared: changesSinceNotCompared.value,
          currentTree: Self.snapshotTree)
      }
      $0.continuousClock = clock
      $0.baseMove = BaseMoveClient { [movedBase] _, _, _, _, _ in movedBase.value }
      $0.snapshots = SnapshotClient { [snapshotRequests, snapshotFailure] request in
        if let failure = snapshotFailure.value { throw failure }
        snapshotRequests.withValue { $0.append(request) }
        return SnapshotResult(tree: Self.snapshotTree, contentNotKept: [])
      }
    } operation: {
      operation()
    }
  }

  /// Observes the store for as long as the test runs.
  func observing(_ review: WindowReviewModel) -> Task<Void, Never> {
    Task { await review.observe() }
  }

  @Test func aLineCommentGoesFromComposerToThread() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }

    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...2), fileIndex: 0))
    let composer = try #require(review.composers.first)
    #expect(diff.attachments.map(\.placement) == [.line(path: "a.swift", side: .new, line: 2)])

    composer.text = "Rename **tax**."
    await withDependencies { $0.date.now = Date(timeIntervalSince1970: 1_800_000_000) } operation: {
      await composer.submitTapped()
    }
    #expect(composer.errorMessage == nil)
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }

    let thread = try #require(review.threads.first)
    #expect(thread.comment.body == "Rename **tax**.")
    #expect(thread.comment.quotedLines == "let tax = 2")
    #expect(thread.comment.fileVersion == Self.newText.id.rawValue)
    #expect(thread.comment.isDraft)
    #expect(review.review?.base == Self.base.rawValue)
    #expect(review.draftCount == 1)
    #expect(diff.attachments == [
      InlineAttachment(id: WindowReviewModel.attachmentID(thread), placement: .line(path: "a.swift", side: .new, line: 2))
    ])
  }

  /// Drafts live in the store, so a window opened later, as after a relaunch, shows them.
  @Test func draftsShowInANewWindow() async throws {
    let first = make()
    let firstObserver = observing(first.0)
    first.1.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(first.0.composers.first)
    composer.text = "Split this file."
    await composer.submitTapped()
    await waitUntil { first.0.threads.count == 1 }
    firstObserver.cancel()

    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    await waitUntil { review.threads.count == 1 }
    #expect(review.threads.first?.comment.body == "Split this file.")
    #expect(diff.attachments.map(\.placement) == [.file(path: "a.swift")])
  }

  @Test func aReviewCommentSitsAboveTheFirstFile() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }

    review.note.text = "Run the formatter."
    await review.note.submitTapped()
    await waitUntil { review.threads.first?.comment.scope == .review }
    #expect(diff.attachments.map(\.placement) == [.top])
  }

  /// The agent edits the file while the reader types: the comment keeps the text and lines the reader saw,
  /// whether or not that text had loaded when the composer opened.
  @Test(arguments: [true, false])
  func aComposerKeepsTheTextItOpenedOn(loaded: Bool) async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    if loaded { _ = await diff.content(file: 0, side: .new) }
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...2), fileIndex: 0))
    let composer = try #require(review.composers.first)

    // A refresh: two lines inserted above.
    let edited = Self.editedText
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(Self.base), head: .workingTree),
      generation: diff.document.generation + 1, firstRowID: diff.document.nextRowID)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "a.swift", mode: .regular, blob: edited.id, lineCount: 5),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 5, lines: Array(repeating: .added, count: 5))])
    diff.replaceDocument(builder.build())

    composer.text = "Why tax?"
    await composer.submitTapped()
    #expect(composer.errorMessage == nil)
    await waitUntil { review.threads.count == 1 }
    let comment = try #require(review.threads.first?.comment)
    #expect(comment.lines == 2...2)
    #expect(comment.quotedLines == "let tax = 2")
    #expect(comment.fileVersion == Self.newText.id.rawValue)
  }

  /// A document of `a.swift` showing the given text, following the one on screen.
  func document(showing text: FileContent, after diff: DiffViewModel) -> DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(Self.base), head: .workingTree),
      generation: diff.document.generation + 1, firstRowID: diff.document.nextRowID)
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "a.swift", mode: .regular, blob: text.id, lineCount: text.lineCount),
      hunks: [
        .init(
          oldStart: 0, oldCount: 0, newStart: 1, newCount: text.lineCount,
          lines: Array(repeating: .added, count: text.lineCount))
      ])
    return builder.build()
  }

  /// Saves a line comment on `a.swift` line 2 and waits for its thread.
  func commentOnTax(_ review: WindowReviewModel, _ diff: DiffViewModel) async throws -> ThreadModel {
    _ = await diff.content(file: 0, side: .new)
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...2), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Why tax?"
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    return try #require(review.threads.first)
  }

  @Test func aThreadFollowsItsLineThroughARefresh() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await commentOnTax(review, diff)
    await waitUntil { thread.anchor != nil }
    #expect(thread.anchor == LineAnchor(status: .current, lines: 2...2))

    diff.replaceDocument(document(showing: Self.editedText, after: diff))
    review.documentDidChange()
    await waitUntil { thread.anchor?.lines == 4...4 }
    #expect(thread.anchor?.status == .current)
    #expect(thread.anchorDescription == "a.swift, line 4, new")
    #expect(diff.attachments.map(\.placement) == [.line(path: "a.swift", side: .new, line: 4)])
  }

  /// A document of added files, following the one on screen.
  func document(adding files: [(String, FileContent)], after diff: DiffViewModel) -> DiffDocument {
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(Self.base), head: .workingTree),
      generation: diff.document.generation + 1, firstRowID: diff.document.nextRowID)
    for (path, text) in files {
      extraTexts.withValue { $0[text.id] = text }
      builder.appendTextFile(
        status: .added, old: nil, new: FileSide(path: path, mode: .regular, blob: text.id, lineCount: text.lineCount),
        hunks: [
          .init(
            oldStart: 0, oldCount: 0, newStart: 1, newCount: text.lineCount,
            lines: Array(repeating: .added, count: text.lineCount))
        ])
    }
    return builder.build()
  }

  /// Rule 5: a commented block the agent moves to another changed file is followed there, and the thread
  /// moves to that file in the diff.
  @Test func aThreadFollowsABlockMovedToAnotherFile() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let block = "let subtotalAmount = 1\nlet discountedPrice = 2\nlet shippingCharge = 3\n"
    diff.replaceDocument(document(adding: [("a.swift", Self.content(block))], after: diff))
    _ = await diff.content(file: 0, side: .new)
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 1...3), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Move these."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    let thread = try #require(review.threads.first)

    diff.replaceDocument(
      document(
        adding: [("a.swift", Self.content("// moved out\n")), ("b.swift", Self.content("// prices\n" + block))],
        after: diff))
    review.documentDidChange()
    await waitUntil { thread.anchor?.status == .moved }
    #expect(thread.anchor == LineAnchor(status: .moved, lines: 2...4, path: "b.swift"))
    #expect(thread.anchorDescription == "b.swift, lines 2\u{2013}4, new")
    #expect(diff.attachments.map(\.placement) == [.line(path: "b.swift", side: .new, line: 4)])
  }

  @Test func aThreadWhoseLinesAreGoneLeavesTheDiff() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await commentOnTax(review, diff)

    diff.replaceDocument(document(showing: Self.withoutTax, after: diff))
    review.documentDidChange()
    await waitUntil { thread.isOutdated }
    #expect(diff.attachments.isEmpty)
    #expect(review.threads.count == 1)

    // The code comes back, and so does the thread.
    diff.replaceDocument(document(showing: Self.newText, after: diff))
    review.documentDidChange()
    await waitUntil { thread.anchor?.status == .current }
    #expect(diff.attachments.map(\.placement) == [.line(path: "a.swift", side: .new, line: 2)])
  }

  @Test func anOpenComposerFollowsItsLineAndStaysWhenItIsGone() async throws {
    let (review, diff) = make()
    _ = await diff.content(file: 0, side: .new)
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 2...2), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Half-written"

    diff.replaceDocument(document(showing: Self.editedText, after: diff))
    review.documentDidChange()
    await waitUntil { composer.anchorStatus != nil }
    #expect(diff.attachments.map(\.placement) == [.line(path: "a.swift", side: .new, line: 4)])

    diff.replaceDocument(document(showing: Self.withoutTax, after: diff))
    review.documentDidChange()
    await waitUntil { composer.anchorStatus == .outdated }
    // The composer stays, at the place its line was, with its text.
    #expect(review.composers.first === composer)
    #expect(composer.text == "Half-written")
    #expect(diff.attachments.count == 1)
  }

  @Test func theInspectorGroupsThreadsByStatus() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let first = try await commentOnTax(review, diff)
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.threads.count == 2 }
    let saved = try #require(review.review)
    _ = try await store.send(saved.id, headCommit: nil)
    await waitUntil { !first.comment.isDraft }
    await first.resolveTapped()
    await waitUntil { first.comment.status == .resolved }

    let sections = ReviewInspector.sections(review.threads)
    #expect(sections.map(\.status) == [.open, .resolved])
    #expect(sections.map { $0.threads.map(\.id) } == [[review.threads[1].id], [first.id]])
  }

  /// "Send to agent" closes a round with the drafts and copies the prompt from the docs.
  @Test func sendingClosesARoundAndCopiesThePrompt() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    var copied: [String] = []
    review.copyPrompt = { copied.append($0) }
    #expect(!review.canSend)
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Split it"
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.canSend }

    await review.sendToAgent { "abc" }
    let saved = try #require(review.review)
    #expect(try await store.rounds(of: saved.id).map(\.number) == [1])
    #expect(try await store.rounds(of: saved.id).first?.headCommit == "abc")
    #expect(copied == [AgentPrompt.text(review: saved.id, openComments: 1)])
    #expect(copied.first?.contains("Review \(saved.id) has 1 open comment on your changes") == true)
    // No Claude Code session works in the worktree, so the prompt was copied.
    #expect(review.lastSend == .copied(round: 1, prompt: copied[0], reason: .noSession))
    #expect(try await store.rounds(of: saved.id).first?.delivery == .copied)
    #expect(sessions.pushes.value.isEmpty)
    await waitUntil { review.threads.first?.comment.isDraft == false }
    #expect(review.draftCount == 0)
  }

  @Test func escapeKeepsTheTextAndCancelDiscardsIt() throws {
    let (review, diff) = make()
    let request = CommentRequest(target: .file(path: "a.swift"), fileIndex: 0)
    diff.commentRequested?(request)
    var composer = try #require(review.composers.first)
    composer.text = "A long thought"
    composer.escapePressed()
    #expect(review.composers.isEmpty)

    diff.commentRequested?(request)
    composer = try #require(review.composers.first)
    #expect(composer.text == "A long thought")
    composer.cancelTapped()

    diff.commentRequested?(request)
    #expect(review.composers.first?.text == "")
  }

  @Test func cancellingAComposerSavesNothing() async throws {
    let (review, diff) = make()
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Never mind"
    composer.cancelTapped()

    #expect(review.composers.isEmpty)
    #expect(diff.attachments.isEmpty)
    #expect(try await store.reviews().isEmpty)
  }

  /// What the reader types in a thread survives an agent's reply arriving from another process.
  @Test func repliesArriveWithoutLosingTheDraft() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Why?"
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 }
    let thread = try #require(review.threads.first)
    let saved = try #require(review.review)
    _ = try await store.send(saved.id, headCommit: nil)
    thread.replyDraft = "half-written"

    // The agent writes through its own connection, then signals, as `diffraction mcp` does.
    let agent = try ReviewStore.open(at: StoreLocation(directory: folder), role: .client)
    let refresher = store.startRefreshingObservers()
    defer { refresher.cancel() }
    _ = try await agent.reply(to: thread.id, body: "Because.", by: .agent(session: "s"), setting: .addressed)
    await waitUntil { review.threads.first?.thread.replies.count == 1 }

    #expect(review.threads.first === thread)
    #expect(thread.replyDraft == "half-written")
    #expect(thread.comment.status == .addressed)
  }

  @Test func resolvingCollapsesAndReopeningExpands() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    diff.commentRequested?(CommentRequest(target: .file(path: "a.swift"), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Hm."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 }
    let thread = try #require(review.threads.first)

    await thread.resolveTapped()
    await waitUntil { thread.comment.status == .resolved }
    #expect(thread.isCollapsed)

    await thread.reopenTapped()
    await waitUntil { thread.comment.status == .open }
    #expect(!thread.isCollapsed)

    thread.replyDraft = "More context"
    await thread.replyTapped()
    await waitUntil { thread.thread.replies.count == 1 }
    #expect(thread.replyDraft.isEmpty)
    #expect(thread.thread.replies.first?.author == .user)
  }

  @Test func anUnavailableStoreIsReported() async {
    let review = withDependencies {
      $0.reviewStore = .unavailable("No store in this test.")
    } operation: {
      WindowReviewModel(key: ReviewKey(repository: repository, comparison: .workingTree))
    }
    await review.observe()
    #expect(review.problem?.contains("No store in this test.") == true)
  }
}

/// Agent sessions for tests: a list the test sets, and pushes recorded instead of written to a socket or queue.
nonisolated final class FakeSessions: Sendable {
  /// One recorded push.
  struct Push: Sendable {
    var text: String
    var route: PushRoute

    /// The inbox socket of a push to Claude Code.
    var socket: String? {
      guard case let .inbox(socket, _) = route else { return nil }
      return socket
    }

    /// The process that must listen on the socket, for a push to Claude Code.
    var pid: Int32? {
      guard case let .inbox(_, pid) = route else { return nil }
      return pid
    }
  }

  /// Every agent's sessions. Each agent lists only its own.
  let live = LockIsolated<[LiveSession]>([])
  let pushes = LockIsolated<[Push]>([])
  let pushError = LockIsolated<(any Error)?>(nil)
  /// Errors that agents' listings throw, by agent.
  let listErrors = LockIsolated<[AgentKind: any Error]>([:])
  /// Each listing's agent and configuration folder.
  let listings = LockIsolated<[(agent: AgentKind, configDirectory: String?)]>([])
  let installed = LockIsolated<[AgentKind: AgentVersion]>([:])

  var client: AgentSessionsClient {
    AgentSessionsClient(
      list: { [self] agent, configDirectory in
        listings.withValue { $0.append((agent, configDirectory)) }
        if let error = listErrors.value[agent] { throw error }
        return live.value.filter { $0.agent == agent }
      },
      installedVersion: { [self] agent in installed.value[agent] },
      push: { [self] text, route in
        if let error = pushError.value { throw error }
        pushes.withValue { $0.append(Push(text: text, route: route)) }
      })
  }

  /// A Claude Code session working in `cwd`, on a tested version, with a socket path that is never opened.
  static func session(
    _ id: String, cwd: String = "/project", name: String? = nil, version: AgentVersion? = AgentVersion([2, 1, 326]),
    status: String = "idle", waitingFor: String? = nil, active: TimeInterval = 0
  ) -> LiveSession {
    LiveSession(
      id: id, pid: 4242, cwd: cwd, name: name, status: status, waitingFor: waitingFor,
      socketPath: "/fake/\(id).sock", version: version, updatedAt: Date(timeIntervalSince1970: active))
  }

  /// A Codex CLI session working in `cwd`, on a tested version.
  static func codex(
    _ id: String, cwd: String = "/project", name: String? = nil, version: AgentVersion? = AgentVersion([0, 174, 0]),
    status: String? = nil, waitingFor: String? = nil, active: TimeInterval = 0, codexHome: String? = nil
  ) -> LiveSession {
    LiveSession(
      agent: .codex, id: id, pid: 5151, cwd: cwd, name: name, status: status, waitingFor: waitingFor,
      version: version, updatedAt: Date(timeIntervalSince1970: active), configDirectory: codexHome)
  }
}

/// Holds the fake diff client's reads of one blob until the test opens it, and says when each starts.
final class ReadGate: Sendable {
  let blob: ObjectID
  let started = AsyncStream.makeStream(of: Void.self)
  private let state = LockIsolated<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

  init(blob: ObjectID) {
    self.blob = blob
  }

  func hold(_ blob: ObjectID) async {
    guard blob == self.blob else { return }
    started.continuation.yield()
    await withCheckedContinuation { continuation in
      let resumeNow = state.withValue { state in
        if state.isOpen { return true }
        state.waiting.append(continuation)
        return false
      }
      if resumeNow { continuation.resume() }
    }
  }

  /// Lets the reads waiting now go. With `staysOpen`, later reads pass too; otherwise they wait again.
  func open(staysOpen: Bool = false) {
    let waiting = state.withValue { state in
      defer { state.waiting = [] }
      state.isOpen = staysOpen
      return state.waiting
    }
    for continuation in waiting { continuation.resume() }
  }
}

/// Waits until a condition on observable state holds, checking again whenever that state changes.
@MainActor
func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
  while !condition() {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let once = Once(continuation)
      withObservationTracking {
        _ = condition()
      } onChange: {
        Task { @MainActor in once.resume() }
      }
      // The state may have changed before tracking began.
      if condition() { once.resume() }
    }
  }
}

/// Resumes a continuation at most once.
@MainActor
final class Once {
  private var continuation: CheckedContinuation<Void, Never>?
  init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

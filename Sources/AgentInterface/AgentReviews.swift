import Foundation
import Git
import ReviewStore

/// What an agent can do with reviews, for the MCP tools and the CLI alike (see docs/agentic-features.md,
/// "Agent interface").
///
/// Agents see only sent comments. Every write is one transaction in the review store, which then signals
/// the app, so a reply appears in an open window at once.
public struct AgentReviews: Sendable {
  let connection: ReviewStoreConnection
  let git: Git?
  /// Where the agent runs, to find the review for "this worktree".
  let workingDirectory: String
  /// Who writes replies and picks reviews up. An agent with no session id here takes the id of the session
  /// ``findSession`` finds.
  let participant: Participant
  /// The agent session the agent runs in, found again for each operation. The first session to read a review
  /// that is not tied to one becomes the session later rounds are pushed to.
  let findSession: @Sendable () -> SessionEnvironment?

  /// `session` is the agent session the agent runs in, as its environment says. Without one, `findSession`
  /// looks for it each time, such as a Codex session, which tells its MCP servers nothing, by the process that
  /// started this one.
  public init(
    connection: ReviewStoreConnection, git: Git?, workingDirectory: String, participant: Participant,
    session: SessionEnvironment? = nil, findSession: (@Sendable () -> SessionEnvironment?)? = nil
  ) {
    self.connection = connection
    self.git = git
    self.workingDirectory = workingDirectory
    self.participant = participant
    // An id alone is Claude Code's by default; the store never changes the agent it recorded first.
    if let known = session ?? participant.session.flatMap({ SessionEnvironment(id: $0).validated }) {
      self.findSession = { known }
    } else {
      self.findSession = findSession ?? { nil }
    }
  }

  /// The session and the participant for one operation.
  private func current() -> (session: SessionEnvironment?, participant: Participant) {
    let session = findSession()
    guard case .agent(nil) = participant, let session else { return (session, participant) }
    return (session, .agent(session: session.id))
  }

  // MARK: Reading

  /// A whole review with its threads and their code. Without an id, the newest review on this worktree
  /// that still has open comments. Reading it records that the agent picked the round up.
  public func showReview(_ id: ReviewID?) async throws(AgentError) -> ReviewReport {
    let store = try await openStore()
    let review = try await findReview(id, in: store)
    let threads = try await call { try await store.threads(in: review.id, includingDrafts: false) }
    guard !threads.isEmpty else { throw .nothingSent(review.id) }
    let round = try await call { try await store.markPickedUp(review.id, by: current().session) }
    let context = await CodeContext.load(for: review, threads: threads, git: git, store: store)
    let others = try await openReviews(in: store).filter { $0.review.id != review.id }.map(\.review.id.description)
    let rounds = try await call { try await store.rounds(of: review.id) }
    return ReviewReport(
      review: review, round: round?.number ?? 0, approvedRound: Self.standingApproval(round, threads: threads),
      checkpointRound: AgentPrompt.checkpoint(before: nil, in: rounds), threads: threads.map { context.report($0) },
      otherOpenReviews: others)
  }

  /// The latest round's number if it approved the changes and the approval still stands: every open thread
  /// is a note sent with it, not yet answered. A thread the user reopened since, by replying, asks for more,
  /// and so does a note the user replied to after the agent did.
  static func standingApproval(_ round: Round?, threads: [ReviewThread]) -> Int? {
    guard let round, round.approved else { return nil }
    let reopened = threads.contains { thread in
      thread.comment.status == .open
        && (thread.comment.roundID != round.id || thread.replies.last?.author == .user)
    }
    return reopened ? nil : round.number
  }

  /// One thread with its code, as in ``showReview(_:)``. Reading it records that the agent picked up the
  /// review's latest round, as reading the whole review does, since an approval's note points at one thread.
  public func showThread(_ id: CommentID) async throws(AgentError) -> ThreadReport {
    let store = try await openStore()
    let thread = try await call { try await store.thread(id, visibleTo: participant) }
    let review = try await call { try await store.review(thread.comment.reviewID) }
    _ = try await call { try await store.markPickedUp(review.id, by: current().session) }
    let context = await CodeContext.load(for: review, threads: [thread], git: git, store: store)
    return context.report(thread)
  }

  /// Every review, newest first, for `diffraction review list`.
  public func listReviews(all: Bool) async throws(AgentError) -> [ReviewSummary] {
    let store = try await openStore()
    let reviews = try await call { try await store.reviews() }
    var summaries: [ReviewSummary] = []
    for review in reviews {
      let threads = try await call { try await store.threads(in: review.id, includingDrafts: true) }
      let rounds = try await call { try await store.rounds(of: review.id) }
      let sent = threads.filter { !$0.comment.isDraft }
      let summary = ReviewSummary(
        review: review, threads: threads, approved: Self.standingApproval(rounds.latestSent, threads: sent) != nil)
      if all || (summary.open > 0 && review.closedAt == nil) { summaries.append(summary) }
    }
    return summaries
  }

  // MARK: Writing

  /// Replies to a thread, and marks it addressed in the same transaction if asked.
  public func reply(to id: CommentID, body: String, addressed: Bool) async throws(AgentError) -> WriteReport {
    let store = try await openStore()
    _ = try await call {
      try await store.reply(to: id, body: body, by: current().participant, setting: addressed ? .addressed : nil)
    }
    return try await writeReport(for: [id], in: store)
  }

  /// Marks comments addressed without a reply, all or none.
  public func markAddressed(_ ids: [CommentID]) async throws(AgentError) -> WriteReport {
    guard !ids.isEmpty else { throw .noCommentIDs }
    let store = try await openStore()
    _ = try await call { try await store.setStatus(.addressed, of: ids, by: current().participant) }
    return try await writeReport(for: ids, in: store)
  }

  // MARK: Helpers

  private func openStore() async throws(AgentError) -> ReviewStore {
    do {
      return try await connection.store()
    } catch {
      throw .store(error)
    }
  }

  private func call<T>(_ body: () async throws -> T) async throws(AgentError) -> T {
    do {
      return try await body()
    } catch let error as StoreError {
      throw AgentError(error)
    } catch {
      // A sandbox, such as Codex's, opens the database but refuses the write.
      let message = error.localizedDescription
      throw .other(message.contains("readonly database") ? message + "\n" + AgentError.sandboxHint : message)
    }
  }

  private func findReview(_ id: ReviewID?, in store: ReviewStore) async throws(AgentError) -> Review {
    if let id { return try await call { try await store.review(id) } }
    // Only this worktree's reviews: a sibling worktree's review belongs to another agent.
    let open = try await openReviews(in: store)
    let here = await currentRepository()
    if let here, let match = open.first(where: { $0.review.worktree == here.topLevel }) { return match.review }
    throw .noOpenReview(here?.topLevel ?? workingDirectory, others: open.map(\.review.id.description))
  }

  /// Reviews with sent comments still open, newest first.
  private func openReviews(in store: ReviewStore) async throws(AgentError) -> [(review: Review, open: Int)] {
    let reviews = try await call { try await store.reviews() }
    var result: [(Review, Int)] = []
    for review in reviews where review.closedAt == nil {
      let threads = try await call { try await store.threads(in: review.id, includingDrafts: false) }
      let open = threads.count { $0.comment.status == .open }
      if open > 0 { result.append((review, open)) }
    }
    return result
  }

  private func currentRepository() async -> Repository? {
    guard let git else { return nil }
    return try? await git.locateRepository(at: workingDirectory)
  }

  private func writeReport(for ids: [CommentID], in store: ReviewStore) async throws(AgentError) -> WriteReport {
    var updated: [WriteReport.Entry] = []
    var reviewID: ReviewID?
    for id in ids {
      let comment = try await call { try await store.comment(id, visibleTo: participant) }
      updated.append(WriteReport.Entry(id: id.description, status: comment.status.rawValue))
      reviewID = comment.reviewID
    }
    guard let reviewID else { throw .noCommentIDs }
    let threads = try await call { try await store.threads(in: reviewID, includingDrafts: false) }
    let open = threads.filter { $0.comment.status == .open }.map(\.id.description)
    return WriteReport(reviewID: reviewID.description, updated: updated, stillOpen: open)
  }
}

/// A mistake or a failure, worded for an agent: each names the next step.
public enum AgentError: Error, Equatable, Sendable, LocalizedError {
  case store(StoreError)
  case unknownComment(CommentID)
  case unknownReview(ReviewID)
  case invalidCommentID(String)
  case invalidReviewID(String)
  case noCommentIDs
  case nothingSent(ReviewID)
  case noOpenReview(String, others: [String])
  case notAllowed(String)
  case emptyBody
  case bodyTooLong(limit: Int)
  case other(String)

  init(_ error: StoreError) {
    switch error {
    case let .commentNotFound(id): self = .unknownComment(id)
    case let .reviewNotFound(id): self = .unknownReview(id)
    case let .notAllowed(message): self = .notAllowed(message)
    case .emptyBody: self = .emptyBody
    case let .bodyTooLong(limit): self = .bodyTooLong(limit: limit)
    default: self = .store(error)
    }
  }

  public var errorDescription: String? {
    switch self {
    case let .store(error):
      Self.storeHint(error)
    case let .unknownComment(id):
      "No comment \(id) has been sent to you. Comment ids look like \"c3\"; call show_review to list them."
    case let .unknownReview(id):
      "No review \(id). Review ids look like \"r2\"; call show_review without an id for this worktree's review."
    case let .invalidCommentID(text):
      "\(text) is not a comment id. Comment ids look like \"c3\"; call show_review to list them."
    case let .invalidReviewID(text):
      "\"\(text)\" is not a review id. Review ids look like \"r2\"."
    case .noCommentIDs:
      "Give at least one comment id, such as \"c3\"."
    case let .nothingSent(id):
      "Review \(id) has no comments sent to you yet. Wait for the user to send it."
    case let .noOpenReview(place, others):
      others.isEmpty
        ? "No review with open comments for this worktree, \(place). Ask the user to send one from Diffraction."
        : "No review with open comments for this worktree, \(place). Reviews for other worktrees are open: \(others.joined(separator: ", ")). Read one only if the user asked you to, by passing its review_id."
    case let .notAllowed(message):
      message
    case .emptyBody:
      "A reply needs some text."
    case let .bodyTooLong(limit):
      "A reply can be at most \(limit / 1024) KB. Say what changed in a few lines; the user can read the code."
    case let .other(message):
      message
    }
  }

  /// What a person or agent should change when the database cannot be used.
  static func storeHint(_ error: StoreError) -> String {
    let message = error.errorDescription ?? "\(error)"
    guard case let .unavailable(path, detail) = error else { return message }
    let lowered = detail.lowercased()
    if lowered.contains("readonly") || lowered.contains("read-only") || lowered.contains("permission")
      || lowered.contains("not permitted") || lowered.contains("unable to open")
    {
      return message
        + "\nDiffraction cannot write \(path). If this runs in an agent's sandbox, use the diffraction MCP tools instead, which run outside it, or allow writes to \((path as NSString).deletingLastPathComponent) in the sandbox settings. For Codex, run diffraction setup codex, which lets these commands run outside its sandbox."
    }
    return message
  }

  /// What to do when an agent's sandbox lets the CLI read the review store but not write it.
  static let sandboxHint =
    "Diffraction cannot write its review store from this sandbox. Use the diffraction MCP tools instead, which run outside it. For Codex, run diffraction setup codex, which lets these commands run outside its sandbox, then restart the session."
}

extension ToolCall {
  /// The Codex thread a tool call comes from. Codex names it in each tool call's `_meta`, as `threadId`, next
  /// to its `x-codex-turn-metadata`; other clients send neither. Verified on Codex 0.174.0.
  public static func codexThread(_ meta: JSON?) -> String? {
    guard let meta, meta["x-codex-turn-metadata"]?.object != nil else { return nil }
    let id = meta["threadId"]?.string ?? meta["x-codex-turn-metadata"]?["thread_id"]?.string
    return id.flatMap { SessionEnvironment.isPlausibleID($0) ? $0 : nil }
  }
}

import CryptoKit
import Dependencies
import Foundation
import Git
import GRDB
import OSLog
import SQLiteData

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "review-store")

/// Identifies the draft review for a comparison: one per comparison in each worktree.
public struct ReviewKey: Hashable, Sendable {
  public var commonDirectory: String
  public var worktree: String
  public var comparison: Comparison

  public init(commonDirectory: String, worktree: String, comparison: Comparison) {
    self.commonDirectory = commonDirectory
    self.worktree = worktree
    self.comparison = comparison
  }

  public init(repository: Repository, comparison: Comparison) {
    self.init(commonDirectory: repository.commonDirectory, worktree: repository.topLevel, comparison: comparison)
  }

  /// The name of the repository's folder of review objects: a readable name, then a hash of the common
  /// directory, so two repositories with the same name never share a folder.
  public var repositoryKey: String {
    let parent = (commonDirectory as NSString).lastPathComponent == ".git"
      ? ((commonDirectory as NSString).deletingLastPathComponent as NSString).lastPathComponent
      : (commonDirectory as NSString).lastPathComponent
    let readable = String(
      parent.unicodeScalars.map { scalar -> Character in
        scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
          ? Character(scalar) : "_"
      }
      .prefix(40))
    let digest = SHA256.hash(data: Data(commonDirectory.utf8)).prefix(8).map { String(format: "%02x", $0) }
    return (readable.isEmpty ? "repository" : readable) + "-" + digest.joined()
  }
}

/// Who makes a change.
public enum Participant: Hashable, Sendable {
  case user
  /// An agent, with its session id if it gave one.
  case agent(session: String?)

  public var author: Author {
    switch self {
    case .user: .user
    case .agent: .agent
    }
  }

  public var session: String? {
    switch self {
    case .user: nil
    case let .agent(session): session
    }
  }
}

/// Where a new comment points.
public enum CommentAnchor: Sendable {
  /// The whole review.
  case review
  /// A whole file, by its display path.
  case file(path: String)
  /// Lines on one side of a file. `content` is that side's whole text, as the diff showed it. It is kept in the
  /// review's object folder, so the comment always knows what it referred to.
  case lines(path: String, side: CommentSide, lines: ClosedRange<Int>, content: FileContent)
}

/// A thread: a comment and its replies, oldest first.
public struct ReviewThread: Hashable, Sendable, Identifiable {
  public var comment: Comment
  public var replies: [Reply]

  public init(comment: Comment, replies: [Reply]) {
    self.comment = comment
    self.replies = replies
  }

  public var id: CommentID { comment.id }

  /// A new agent question is for the user until they reply or explicitly reopen it.
  public var awaitingUser: Bool {
    comment.author == .agent && comment.status == .open && comment.statusChangedAt == nil
      && !replies.contains { $0.author == .user }
  }

  public var openForAgent: Bool { comment.status == .open && !comment.isDraft && !awaitingUser }

  /// When the thread was last written in or edited.
  public var lastWrittenAt: Date {
    replies.map(\.createdAt).reduce(max(comment.createdAt, comment.updatedAt), max)
  }

  /// When the thread was last written in, edited, or given another status (issue #73).
  public var lastActivityAt: Date {
    max(lastWrittenAt, comment.statusChangedAt ?? lastWrittenAt)
  }

  /// A fingerprint of a review's threads: each comment's status, round, text, and follow-up, and its replies.
  /// Any comment, reply, edit, status change, or deletion changes it. A checkpoint keeps the one it was made
  /// with, and can be undone only while it still matches (issue #63).
  public static func state(of threads: [ReviewThread]) -> String {
    var text = ""
    for thread in threads.sorted(by: { $0.comment.id.rawValue < $1.comment.id.rawValue }) {
      let comment = thread.comment
      text += "\(comment.id.rawValue)|\(comment.status.rawValue)|\(comment.roundID?.rawValue ?? 0)|"
      text += "\(comment.updatedAt.timeIntervalSince1970)|\(comment.hasUnsentFollowUp)|\(comment.body)|"
      text += thread.replies.map { "\($0.id.rawValue)" }.joined(separator: ",") + "\n"
    }
    return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

extension ReviewStore {
  // MARK: Reviews

  /// The open review for a comparison, if one has been started.
  @concurrent public func draftReview(for key: ReviewKey) async throws -> Review? {
    try await read { db in try Review.openReview(for: key).fetchOne(db) }
  }

  /// The open review for a comparison, started now if there is none. A new review pins `base`.
  ///
  /// A new review is tied to `session`, the agent session that launched the window, if there is one.
  ///
  /// Two windows or processes starting the same review at once get the same one: the lookup and the insert
  /// share one immediate transaction, and a unique index allows one open review per comparison.
  @concurrent public func startReview(
    for key: ReviewKey, base: ObjectID, launchedBy session: SessionEnvironment? = nil
  ) async throws -> Review {
    @Dependency(\.date.now) var now
    return try await write { db in
      if let existing = try Review.openReview(for: key).fetchOne(db) { return existing }
      if let session { try Self.record(session, at: now, db) }
      return try Review.insert {
        Review.Draft(
          repositoryKey: key.repositoryKey, commonDirectory: key.commonDirectory, worktree: key.worktree,
          comparison: key.comparison.storageKey, base: base.rawValue, objectFormat: ObjectFormat(of: base),
          createdAt: now, agentSession: session?.id, agentTie: session == nil ? nil : .launch)
      }
      .returning(\.self)
      .fetchOne(db)!
    }
  }

  @concurrent public func review(_ id: ReviewID) async throws -> Review {
    try await read { db in
      guard let review = try Review.find(id).fetchOne(db) else { throw StoreError.reviewNotFound(id) }
      return review
    }
  }

  /// Every review, newest first.
  @concurrent public func reviews() async throws -> [Review] {
    try await read { db in try Review.order { $0.id.desc() }.fetchAll(db) }
  }

  /// Closes a review, so its comparison's next comment starts a new one.
  @concurrent public func closeReview(_ id: ReviewID) async throws {
    @Dependency(\.date.now) var now
    try await write { db in
      guard try Review.find(id).fetchOne(db) != nil else { throw StoreError.reviewNotFound(id) }
      try Review.find(id).update { $0.closedAt = #bind(now) }.execute(db)
    }
  }

  /// Remembers whether the review's window shows "Changes Since My Review", so the next window for it, such
  /// as one `diffraction .` opens, does too (issue #56).
  @concurrent public func setShowsChangesSince(_ shows: Bool, for id: ReviewID) async throws {
    try await write { db in
      try Review.find(id).update { $0.showsChangesSince = shows }.execute(db)
    }
  }

  /// Moves the review's base, as after the agent rebased onto newer upstream commits, so the review shows only
  /// the agent's changes (issue #60). Rounds keep the base their snapshot was built on.
  @concurrent public func moveBase(of id: ReviewID, to base: ObjectID) async throws {
    try await write { db in
      guard let review = try Review.find(id).fetchOne(db) else { throw StoreError.reviewNotFound(id) }
      guard review.base != base.rawValue else { return }
      try Round.where { $0.reviewID.eq(id) && $0.base.is(nil) }
        .update { $0.base = #bind(review.base) }
        .execute(db)
      try Review.find(id).update { $0.base = #bind(base.rawValue) }.execute(db)
    }
  }

  /// Deletes a review, its comments, and its objects.
  ///
  /// Once the rows are gone the review is deleted. A folder of objects that cannot be removed is logged and
  /// left behind, since nothing refers to it any more.
  @concurrent public func deleteReview(_ id: ReviewID) async throws {
    let review = try await write { db in
      guard let review = try Review.find(id).fetchOne(db) else { throw StoreError.reviewNotFound(id) }
      try Review.find(id).delete().execute(db)
      return review
    }
    removeObjectsLeavingRows(of: review)
  }

  /// Removes a deleted review's objects, logging a failure instead of throwing.
  private func removeObjectsLeavingRows(of review: Review) {
    do {
      try objects.removeObjects(of: review)
    } catch {
      logger.error(
        "Could not remove the objects of deleted review \(review.id, privacy: .public): \(error.localizedDescription, privacy: .public)"
      )
    }
  }

  // MARK: Comments

  /// Adds a comment to a review. User comments start as private drafts. Agent comments are visible immediately.
  ///
  /// A line comment's file content is written into the review's object folder first, so the row never names
  /// an object that is not there.
  @concurrent public func addComment(
    _ anchor: CommentAnchor, body: String, to review: Review, by participant: Participant = .user
  ) async throws -> Comment {
    let body = try Self.validBody(body)
    @Dependency(\.date.now) var now
    var draft = Comment.Draft(
      reviewID: review.id, scope: .review, body: body, status: .open, author: participant.author,
      authorSession: participant.session, createdAt: now, updatedAt: now)

    switch anchor {
    case .review:
      break
    case let .file(path):
      draft.scope = .file
      draft.path = path
    case let .lines(path, side, lines, content):
      guard lines.lowerBound >= 1, lines.upperBound <= content.lineCount else {
        throw StoreError.invalidAnchor(
          "Lines \(lines.lowerBound) to \(lines.upperBound) are outside \(path), which has \(content.lineCount).")
      }
      let stored = content.storedBytes
      let version: ObjectID
      do {
        version = try objects.writeBlob(stored, format: review.objectFormat, into: objects.directory(for: review))
      } catch {
        throw StoreError.objects(error)
      }
      if version != content.id {
        // The bytes are kept under the id they hash to, so the comment still reads them back correctly.
        reportIssue("The content of \(path) hashed to \(version.short), not \(content.id.short).")
      }
      draft.scope = .line
      draft.path = path
      draft.side = side
      draft.startLine = lines.lowerBound
      draft.endLine = lines.upperBound
      draft.quotedLines = lines.map { content.line($0) }.joined(separator: "\n")
      draft.fileVersion = version.rawValue
    }

    let insert = draft
    do {
      return try await write { db in
        guard let current = try Review.find(review.id).fetchOne(db) else { throw StoreError.reviewNotFound(review.id) }
        if case .agent = participant {
          guard current.closedAt == nil else { throw StoreError.notAllowed("This review is closed.") }
          guard current.base == review.base else { throw StoreError.notAllowed("The review base moved. Retry the comment.") }
        }
        return try Comment.insert { insert }.returning(\.self).fetchOne(db)!
      }
    } catch StoreError.reviewNotFound(let id) {
      // The review was deleted while its blob was written, which may have made its folder again.
      removeObjectsLeavingRows(of: review)
      throw StoreError.reviewNotFound(id)
    }
  }

  /// Changes the text of the user's own comment.
  @concurrent public func editComment(_ id: CommentID, body: String) async throws {
    let body = try Self.validBody(body)
    @Dependency(\.date.now) var now
    try await write { db in
      guard let comment = try Comment.find(id).where({ $0.author.eq(Author.user) }).fetchOne(db) else {
        throw StoreError.commentNotFound(id)
      }
      guard body != comment.body else { return }
      // Like a user reply, a sent edit reopens the thread so the next round sends it.
      try Comment.find(id).update {
        $0.body = body
        $0.updatedAt = now
        if !comment.isDraft {
          $0.hasUnsentFollowUp = true
          if comment.status != .open {
            $0.status = #bind(CommentStatus.open)
            $0.statusChangedAt = #bind(now)
          }
        }
      }
      .execute(db)
    }
  }

  /// Deletes a comment and its replies. Its file content stays in the review's folder until the review goes.
  @concurrent public func deleteComment(_ id: CommentID) async throws {
    try await write { db in
      guard try Comment.find(id).fetchOne(db) != nil else { throw StoreError.commentNotFound(id) }
      try Comment.find(id).delete().execute(db)
    }
  }

  /// The comment with this id. An agent never sees drafts.
  @concurrent public func comment(_ id: CommentID, visibleTo participant: Participant = .user) async throws -> Comment {
    try await read { db in try Self.visibleComment(id, to: participant, db) }
  }

  // MARK: Replies and status

  /// Adds a reply to a thread, and optionally changes the thread's status in the same transaction.
  ///
  /// An agent may only mark a thread addressed. A resolved thread stays resolved when an agent replies.
  /// The user's reply to a sent thread that is addressed or resolved reopens it, as on GitHub, so the next
  /// send points the agent at it (issue #36).
  @concurrent public func reply(
    to id: CommentID, body: String, by participant: Participant, setting status: CommentStatus? = nil
  ) async throws -> Reply {
    let body = try Self.validBody(body)
    if case .agent = participant, let status, status != .addressed {
      throw StoreError.notAllowed("An agent can mark a comment addressed, but only the user can resolve or reopen it.")
    }
    @Dependency(\.date.now) var now
    return try await write { db in
      let comment = try Self.visibleComment(id, to: participant, db)
      let reply = try Reply.insert {
        Reply.Draft(
          commentID: id, body: body, author: participant.author, authorSession: participant.session, createdAt: now)
      }
      .returning(\.self)
      .fetchOne(db)!
      let reopens = status == nil && participant.author == .user && !comment.isDraft && comment.status != .open
      if let status = status ?? (reopens ? .open : nil),
        let next = Self.nextStatus(of: comment, to: status, by: participant), next != comment.status
      {
        try Comment.find(id).update {
          $0.status = next
          $0.statusChangedAt = #bind(now)
        }
        .execute(db)
      }
      // The user's reply in a sent thread is a follow-up the next round sends.
      if participant.author == .user, !comment.isDraft, !comment.hasUnsentFollowUp {
        try Comment.find(id).update { $0.hasUnsentFollowUp = true }.execute(db)
      }
      return reply
    }
  }

  /// Sets the status of several comments in one transaction, and returns them as they now stand.
  ///
  /// An agent may only mark comments addressed within one review, and a resolved comment stays resolved.
  /// Every id must name a comment the participant can see, or nothing changes.
  @concurrent public func setStatus(
    _ status: CommentStatus, of ids: [CommentID], by participant: Participant
  ) async throws -> [Comment] {
    if case .agent = participant, status != .addressed {
      throw StoreError.notAllowed("An agent can mark a comment addressed, but only the user can resolve or reopen it.")
    }
    @Dependency(\.date.now) var now
    return try await write { db in
      let comments = try ids.map { try Self.visibleComment($0, to: participant, db) }
      if case .agent = participant, let first = comments.first,
        comments.contains(where: { $0.reviewID != first.reviewID })
      {
        throw StoreError.notAllowed("Mark comments addressed one review at a time.")
      }
      return try comments.map { comment in
        var comment = comment
        if let next = Self.nextStatus(of: comment, to: status, by: participant), next != comment.status {
          // The user reopening a sent thread is a follow-up the next round sends.
          let reopens = next == .open && !comment.isDraft && participant.author == .user
          try Comment.find(comment.id).update {
            $0.status = next
            $0.statusChangedAt = #bind(now)
            if reopens { $0.hasUnsentFollowUp = true }
          }
          .execute(db)
          comment.status = next
          comment.statusChangedAt = now
          if reopens { comment.hasUnsentFollowUp = true }
        }
        return comment
      }
    }
  }

  // MARK: Agent sessions

  /// Ties a review to an agent session, or with `nil` and a user tie, to copying the prompt. With no tie at all,
  /// the review is untied, and the next send matches sessions by directory. The session's socket and
  /// configuration folder are recorded, so a later send can reach it.
  ///
  /// A launch never replaces the user's choice: a session that runs `diffraction` takes over a review tied by
  /// launch, by reader, or not at all, but not one the user tied, to a session or to copying. Returns whether
  /// the tie changed.
  @discardableResult
  @concurrent public func tie(
    _ reviewID: ReviewID, to session: SessionEnvironment?, by tie: AgentTie?
  ) async throws -> Bool {
    @Dependency(\.date.now) var now
    return try await write { db in
      guard let review = try Review.find(reviewID).fetchOne(db) else { throw StoreError.reviewNotFound(reviewID) }
      if let session { try Self.record(session, at: now, db) }
      if tie == .launch && review.agentTie == .user { return false }
      try Review.find(reviewID).update {
        $0.agentSession = #bind(tie == nil ? nil : session?.id)
        $0.agentTie = #bind(tie)
      }
      .execute(db)
      return true
    }
  }

  /// What Diffraction last heard from a session about itself, if anything.
  @concurrent public func agentSession(_ id: String) async throws -> AgentSession? {
    try await read { db in try AgentSession.find(id).fetchOne(db) }
  }

  /// Records a session, or updates what is known about it. A value the session no longer reports is kept.
  static func record(_ session: SessionEnvironment, at now: Date, _ db: Database) throws {
    if var known = try AgentSession.find(session.id).fetchOne(db) {
      known.socketPath = session.socketPath ?? known.socketPath
      known.configDirectory = session.configDirectory ?? known.configDirectory
      // A session id names one agent's session. A report that only names the id defaults to Claude Code, so
      // it never changes the agent recorded first.
      known.seenAt = now
      try AgentSession.update(known).execute(db)
    } else {
      try AgentSession.insert { AgentSession(session, seenAt: now) }.execute(db)
    }
  }

  // MARK: Rounds

  /// What a round records beside its time and HEAD (see docs/agentic-features.md, "Consistency").
  public struct RoundRecord: Hashable, Sendable {
    /// The snapshot, already written into the review's object folder.
    public var snapshot: SnapshotResult?
    /// Why there is no snapshot, if there is none.
    public var snapshotProblem: String?
    public var changedAfterViewing: [String]
    /// Whether other files may also have changed unseen, after a rescan.
    public var changedAfterViewingUnknown: Bool
    public var agentBusy: Bool?
    public var approvedCommit: String?

    public init(
      snapshot: SnapshotResult? = nil, snapshotProblem: String? = nil, changedAfterViewing: [String] = [],
      changedAfterViewingUnknown: Bool = false, agentBusy: Bool? = nil
    ) {
      self.snapshot = snapshot
      self.snapshotProblem = snapshotProblem
      self.changedAfterViewing = changedAfterViewing
      self.changedAfterViewingUnknown = changedAfterViewingUnknown
      self.agentBusy = agentBusy
    }
  }

  /// Sends a review: closes a round, and the review's draft comments join it. Returns the new round.
  ///
  /// A round with no new comments is allowed, such as one that only reopens threads. A closed review cannot
  /// be sent. The round's snapshot objects must already be in the review's folder, so the row never names a
  /// missing tree.
  @concurrent public func send(
    _ reviewID: ReviewID, headCommit: String?, record: RoundRecord = RoundRecord()
  ) async throws -> Round {
    try await write { db in try Self.closeRound(reviewID, headCommit: headCommit, record: record, kind: .feedback, db) }
  }

  /// Marks the code reviewed: closes a checkpoint round with the snapshot of the diff on screen, so "changes
  /// since" starts from here, and tells the agent nothing (issue #63).
  ///
  /// Open threads stay open, and drafts stay drafts for the next send: no comment joins a checkpoint, and the
  /// follow-ups waiting for the next round still wait.
  @concurrent public func markReviewed(
    _ reviewID: ReviewID, headCommit: String?, record: RoundRecord = RoundRecord()
  ) async throws -> Round {
    try await write { db in
      try Self.closeRound(reviewID, headCommit: headCommit, record: record, kind: .checkpoint, db)
    }
  }

  /// Takes back a checkpoint, while it is the latest round and the review's comments are as they were when
  /// it was made: no comment, reply, edit, status change, or deletion since.
  ///
  /// A checkpoint that started the review, with no comment and no other round, takes the review with it, so
  /// the window follows HEAD again as before. Returns whether it did.
  @discardableResult
  @concurrent public func undoCheckpoint(_ roundID: RoundID) async throws -> Bool {
    let deleted: Review? = try await write { db in
      guard let round = try Round.find(roundID).fetchOne(db), round.checkpoint else {
        throw StoreError.notAllowed("Round \(roundID.rawValue) is not a checkpoint.")
      }
      let latest = try Round.where { $0.reviewID.eq(round.reviewID) }.select { $0.number.max() }.fetchOne(db) ?? nil
      guard latest == round.number else {
        throw StoreError.notAllowed("Round \(round.number) is no longer the latest round.")
      }
      let threads = try Self.threads(in: round.reviewID, includingDrafts: true, db)
      guard let state = round.checkpointState, ReviewThread.state(of: threads) == state else {
        throw StoreError.notAllowed("Comments changed after round \(round.number), so it cannot be undone.")
      }
      try Round.find(roundID).delete().execute(db)
      guard threads.isEmpty, round.number == 1, let review = try Review.find(round.reviewID).fetchOne(db) else {
        return nil
      }
      try Review.find(review.id).delete().execute(db)
      return review
    }
    guard let deleted else { return false }
    removeObjectsLeavingRows(of: deleted)
    return true
  }

  /// What a round closes as.
  enum RoundKind {
    case feedback
    case approval
    case checkpoint
  }

  /// Approves the changes: closes a round that asks for nothing more, with the snapshot of the diff on screen,
  /// so "changes since" starts from what was approved (issue #37).
  ///
  /// Threads the agent addressed are resolved. A draft review comment goes with the approval as its note.
  /// Nothing else may be waiting: an open thread, or a draft on a line or file, is feedback to send instead.
  @concurrent public func approve(
    _ reviewID: ReviewID, headCommit: String?, record: RoundRecord = RoundRecord()
  ) async throws -> Round {
    try await write { db in
      let comments = try Comment.where { $0.reviewID.eq(reviewID) }.fetchAll(db)
      if comments.contains(where: { !$0.isDraft && $0.status == .open }) {
        throw StoreError.notAllowed("Review \(reviewID) has open comments. Send them, or resolve them, before approving.")
      }
      if comments.contains(where: { $0.isDraft && $0.scope != .review }) {
        throw StoreError.notAllowed("Review \(reviewID) has draft comments on the code. Send them instead of approving.")
      }
      let round = try Self.closeRound(reviewID, headCommit: headCommit, record: record, kind: .approval, db)
      try Comment.where { $0.reviewID.eq(reviewID) && $0.status.eq(CommentStatus.addressed) }
        .update {
          $0.status = #bind(CommentStatus.resolved)
          $0.statusChangedAt = #bind(round.sentAt)
        }
        .execute(db)
      return round
    }
  }

  /// Closes the review's next round, which the draft comments join, unless it is a checkpoint.
  private static func closeRound(
    _ reviewID: ReviewID, headCommit: String?, record: RoundRecord, kind: RoundKind, _ db: Database
  ) throws -> Round {
    @Dependency(\.date.now) var now
    guard let review = try Review.find(reviewID).fetchOne(db) else { throw StoreError.reviewNotFound(reviewID) }
    guard review.closedAt == nil else { throw StoreError.notAllowed("Review \(reviewID) is closed.") }
    let last = try Round.where { $0.reviewID.eq(reviewID) }.select { $0.number.max() }.fetchOne(db) ?? nil
    let checkpointState =
      kind == .checkpoint ? ReviewThread.state(of: try threads(in: reviewID, includingDrafts: true, db)) : nil
    let round = try Round.insert {
      Round.Draft(
        reviewID: reviewID, number: (last ?? 0) + 1, sentAt: now, headCommit: headCommit,
        snapshotTree: record.snapshot?.tree.rawValue, agentBusy: record.agentBusy,
        contentNotKept: record.snapshot?.contentNotKept ?? [], changedAfterViewing: record.changedAfterViewing,
        changedAfterViewingUnknown: record.changedAfterViewingUnknown, snapshotProblem: record.snapshotProblem,
        approved: kind == .approval, checkpoint: kind == .checkpoint,
        checkpointState: checkpointState, base: review.base, approvedCommit: record.approvedCommit)
    }
    .returning(\.self)
    .fetchOne(db)!
    // A checkpoint sends nothing, so drafts and follow-ups wait for the next send.
    guard kind != .checkpoint else { return round }
    try Comment.where { $0.reviewID.eq(reviewID) && $0.author.eq(Author.user) && $0.roundID.is(nil) }
      .update { $0.roundID = #bind(round.id) }
      .execute(db)
    // The round sends every follow-up, as it sends every draft.
    try Comment.where { $0.reviewID.eq(reviewID) && $0.hasUnsentFollowUp }
      .update { $0.hasUnsentFollowUp = false }
      .execute(db)
    return round
  }

  /// The review's rounds, oldest first.
  @concurrent public func rounds(of reviewID: ReviewID) async throws -> [Round] {
    try await read { db in try Round.where { $0.reviewID.eq(reviewID) }.order(by: \.number).fetchAll(db) }
  }

  /// Records how a round's prompt reached the agent.
  @concurrent public func recordDelivery(_ delivery: Delivery, of roundID: RoundID, to session: String?) async throws {
    try await write { db in
      try Round.find(roundID).update {
        $0.delivery = #bind(delivery)
        $0.deliveredTo = #bind(session)
      }
      .execute(db)
    }
  }

  /// Records that an agent read the review, on its latest round. The first reader since the send is kept.
  /// Returns the round, or nil if the review has never been sent.
  ///
  /// A review that is not tied to a session is tied to its first reader, so later rounds are pushed to it
  /// (see docs/agentic-features.md, "Choosing the session").
  @discardableResult
  @concurrent public func markPickedUp(_ reviewID: ReviewID, by session: SessionEnvironment?) async throws -> Round? {
    try await write { db in try Self.pickUp(reviewID, by: session, db).round }
  }

  /// Read and acknowledge the same send. A review without sent threads must not acquire a reader.
  @concurrent public func pickUpReview(
    _ id: ReviewID, by session: SessionEnvironment?
  ) async throws -> (review: Review, threads: [ReviewThread], rounds: [Round])? {
    try await write { db in
      let threads = try Self.threads(in: id, includingDrafts: false, db)
      guard !threads.isEmpty else { return nil }
      let pickup = try Self.pickUp(id, by: session, db)
      let rounds = try Round.where { $0.reviewID.eq(id) }.order(by: \.number).fetchAll(db)
      return (pickup.review, threads, rounds)
    }
  }

  /// Validate visibility and read the replies in the transaction that picks up the review.
  @concurrent public func pickUpThread(
    _ id: CommentID, visibleTo participant: Participant, by session: SessionEnvironment?
  ) async throws -> (review: Review, thread: ReviewThread) {
    try await write { db in
      let thread = try Self.thread(id, visibleTo: participant, db)
      let pickup = try Self.pickUp(thread.comment.reviewID, by: session, db)
      return (pickup.review, thread)
    }
  }

  private static func pickUp(
    _ reviewID: ReviewID, by session: SessionEnvironment?, _ db: Database
  ) throws -> (review: Review, round: Round?) {
    @Dependency(\.date.now) var now
    guard var review = try Review.find(reviewID).fetchOne(db) else { throw StoreError.reviewNotFound(reviewID) }
    if let session {
      try Self.record(session, at: now, db)
      if review.agentTie == nil {
        try Review.find(reviewID).update {
          $0.agentSession = #bind(session.id)
          $0.agentTie = #bind(AgentTie.reader)
        }
        .execute(db)
        review.agentSession = session.id
        review.agentTie = .reader
      }
    }
    // A checkpoint was never sent, so the agent picks up the latest round that was.
    let latest = Round.where { $0.reviewID.eq(reviewID) && !$0.checkpoint }.order { $0.number.desc() }
    guard var round = try latest.fetchOne(db) else { return (review, nil) }
    if round.pickedUpAt == nil {
      try Round.find(round.id).update {
        $0.pickedUpAt = #bind(now)
        $0.pickedUpBy = #bind(session?.id)
      }
      .execute(db)
      round.pickedUpAt = now
      round.pickedUpBy = session?.id
    }
    return (review, round)
  }

  // MARK: Threads

  /// A review's threads, in the order they were written. Drafts are left out unless asked for.
  @concurrent public func threads(in reviewID: ReviewID, includingDrafts: Bool) async throws -> [ReviewThread] {
    try await read { db in try Self.threads(in: reviewID, includingDrafts: includingDrafts, db) }
  }

  /// The thread a comment starts. An agent never sees drafts.
  @concurrent public func thread(
    _ id: CommentID, visibleTo participant: Participant = .user
  ) async throws -> ReviewThread {
    try await read { db in try Self.thread(id, visibleTo: participant, db) }
  }

  private static func thread(_ id: CommentID, visibleTo participant: Participant, _ db: Database) throws -> ReviewThread {
    let comment = try Self.visibleComment(id, to: participant, db)
    let replies = try Reply.where { $0.commentID.eq(id) }.order(by: \.id).fetchAll(db)
    return ReviewThread(comment: comment, replies: replies)
  }

  static func threads(in reviewID: ReviewID, includingDrafts: Bool, _ db: Database) throws -> [ReviewThread] {
    guard try Review.find(reviewID).fetchOne(db) != nil else { throw StoreError.reviewNotFound(reviewID) }
    let comments = try Comment.where { $0.reviewID.eq(reviewID) && (includingDrafts || $0.roundID.isNot(nil) || $0.author.eq(Author.agent)) }
      .order(by: \.id)
      .fetchAll(db)
    let replies = try Reply.join(Comment.all) { $0.commentID.eq($1.id) }
      .where { $1.reviewID.eq(reviewID) }
      .order { reply, _ in reply.id }
      .select { reply, _ in reply }
      .fetchAll(db)
    let byComment = Dictionary(grouping: replies, by: \.commentID)
    return comments.map { ReviewThread(comment: $0, replies: byComment[$0.id] ?? []) }
  }

  // MARK: Rules

  /// The longest comment or reply, in UTF-8 bytes: the most the thread view parses as Markdown.
  public static let maximumBodyBytes = 256 * 1024

  static func validBody(_ body: String) throws(StoreError) -> String {
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw .emptyBody }
    guard body.utf8.count <= maximumBodyBytes else { throw .bodyTooLong(limit: maximumBodyBytes) }
    return body
  }

  /// A comment the participant may see and act on. Agents never see drafts.
  static func visibleComment(_ id: CommentID, to participant: Participant, _ db: Database) throws -> Comment {
    guard let comment = try Comment.find(id).fetchOne(db) else { throw StoreError.commentNotFound(id) }
    if case .agent = participant, comment.isDraft { throw StoreError.commentNotFound(id) }
    return comment
  }

  /// The status a change leaves a comment in, or nil if the comment keeps its status.
  static func nextStatus(of comment: Comment, to status: CommentStatus, by participant: Participant)
    -> CommentStatus?
  {
    switch participant {
    case .user: status
    case .agent: comment.status == .resolved ? nil : status
    }
  }
}

extension Review {
  static func openReview(for key: ReviewKey) -> Where<Review> {
    Review.where {
      $0.commonDirectory.eq(key.commonDirectory) && $0.worktree.eq(key.worktree)
        && $0.comparison.eq(key.comparison.storageKey) && $0.closedAt.is(nil)
    }
  }
}

// MARK: - Observation

/// A comparison's open review and its threads, drafts included, as one window shows them.
public struct ReviewSnapshot: Hashable, Sendable {
  public var review: Review?
  public var threads: [ReviewThread]
  /// The review's rounds, oldest first.
  public var rounds: [Round]
  /// What is known about the session the review is tied to.
  public var session: AgentSession?

  public init(review: Review?, threads: [ReviewThread], rounds: [Round] = [], session: AgentSession? = nil) {
    self.review = review
    self.threads = threads
    self.rounds = rounds
    self.session = session
  }
}

extension ReviewStore {
  /// The open review for a comparison and its threads, now and after every change, in this process or,
  /// through the change signal, in another.
  ///
  /// The sequence ends with an error if the schema changes under it.
  public func observeReview(for key: ReviewKey) -> some AsyncSequence<ReviewSnapshot, any Error> {
    ValueObservation.tracking { db in
      try Schema.check(db)
      let review = try Review.openReview(for: key).fetchOne(db)
      let threads = try review.map { try Self.threads(in: $0.id, includingDrafts: true, db) } ?? []
      let rounds = try review.map { review in
        try Round.where { $0.reviewID.eq(review.id) }.order(by: \.number).fetchAll(db)
      } ?? []
      let session = try review?.agentSession.flatMap { try AgentSession.find($0).fetchOne(db) }
      return ReviewSnapshot(review: review, threads: threads, rounds: rounds, session: session)
    }
    .removeDuplicates()
    .values(in: database)
  }
}

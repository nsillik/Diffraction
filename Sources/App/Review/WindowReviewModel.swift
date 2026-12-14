import AppKit
import Dependencies
import DiffViewer
import Foundation
import Git
import Observation
import OSLog
import ReviewStore
import ReviewUI
import SwiftUI

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "review")

/// A window's review: its comparison's draft review and threads, and the comments being written.
///
/// Threads come from the review store, observed for as long as the window is open, so a comment saved
/// elsewhere or an agent's reply appears in place. The model keeps one ``ThreadModel`` per thread and
/// updates it in place, so what the reader is typing in a thread survives. It tells the diff where each
/// thread and composer goes, and makes their views.
@MainActor
@Observable
final class WindowReviewModel {
  let key: ReviewKey
  /// The comparison's open review, once it has one.
  private(set) var review: Review?
  /// Threads in the order they were written.
  private(set) var threads: [ThreadModel] = []
  /// New comments being written, in the order they were started.
  private(set) var composers: [ComposerModel] = []
  /// The note being written at the bottom of the inspector, which becomes a review comment (issue #76).
  let note = ComposerModel(target: .review, actions: nil)
  /// Opens the inspector, where the note field is, with the field on. The window provides it.
  @ObservationIgnored var showNoteField: (() -> Void)?
  /// Gives the keys to whichever diff is on screen, a commit's too. The window provides it.
  @ObservationIgnored var focusDiffOnScreen: (() -> Void)?
  /// Why comments are unavailable, if the store could not be opened or read.
  private(set) var problem: String?
  /// What the last "Send to agent" did, or why it failed.
  private(set) var lastSend: SendOutcome?
  /// The review's rounds, oldest first.
  private(set) var rounds: [Round] = [] {
    didSet { roundsDidChange(from: oldValue) }
  }
  /// What the reader chose to count the changes since from, or nil for the latest round (issue #74).
  private var chosenPoint: ChangesSincePoint?
  /// What is known about the session the review is tied to.
  private(set) var tiedSession: AgentSession?
  /// The session that ran `diffraction` for this window, until the review exists to be tied to it.
  private(set) var launchSession: SessionEnvironment?
  /// Running agent sessions, Claude Code's and Codex's, as last listed, for names and delivery state.
  private(set) var liveSessions: [LiveSession] = []
  /// A choice of session the user is asked to make, in a sheet.
  var sessionChoice: SessionChoice?

  enum SendOutcome: Equatable {
    /// The prompt was written to a session's inbox socket. `approval` says the round approved the changes, and
    /// `again` that Send Again repeated it.
    case pushed(round: Int, session: String, approval: Bool = false, again: Bool = false)
    /// The prompt was copied, because of `reason`.
    case copied(round: Int, prompt: String, reason: CopyReason, approval: Bool = false, again: Bool = false)
    /// The round approved the changes, and the agent was not told, as Approve Without Notifying does.
    case approvedQuietly(round: Int)
    /// The user marked the code reviewed: a checkpoint, which tells the agent nothing (issue #63).
    case markedReviewed(round: Int)
    /// The checkpoint was taken back. `removedReview` says the review it had started went with it.
    case checkpointUndone(round: Int, removedReview: Bool = false)
    case failed(String)
  }

  /// What a round tells the agent: feedback to act on, or that the user approved the changes (issue #37).
  enum RoundKind: Equatable, Sendable {
    case feedback
    case approval
    /// The user marked the code reviewed. Changes since start here, and nothing is sent (issue #63).
    case checkpoint
  }

  /// Sessions offered to the user: when Send finds several in the worktree, or when the user changes the
  /// review's session.
  struct SessionChoice: Identifiable {
    enum Purpose: Equatable {
      /// A send waits for the choice.
      case send
      /// The user is changing the review's session.
      case change
    }

    let id = UUID()
    var sessions: [LiveSession]
    var purpose: Purpose
    /// Why no sessions could be listed, if none could.
    var problem: String?
    /// Which agents' sessions could not be listed, when others' could, so the list may be missing some.
    var unlisted: String?
  }

  /// Whether a pushed round has reached the agent (see docs/agentic-features.md, "Live push").
  enum DeliveryState: Equatable {
    /// Written to the socket. The socket answers nothing, so this does not prove the session read it.
    case sent
    /// The session waits for the user to answer a permission prompt, so the message waits too.
    case waitingOnPermission
    /// An agent read the review.
    case pickedUp
  }

  /// Puts the prompt where the user pastes it from. Tests replace it, so they never touch the clipboard.
  @ObservationIgnored var copyPrompt: @MainActor (String) -> Void = { prompt in
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(prompt, forType: .string)
  }

  @ObservationIgnored private weak var diff: DiffViewModel?
  /// The changes since the latest round, while they show. Their new side is the review's, so new-side threads,
  /// file and review threads, and composers show there too, and comments started there join the review
  /// (issue #38).
  @ObservationIgnored private weak var changesSinceDiff: DiffViewModel?
  /// Called when the review's pinned base is first known, or changes, so the window compares against it.
  @ObservationIgnored var baseChanged: ((ObjectID?) -> Void)?
  /// Called after each snapshot from the store is applied, such as the first, which says whether the window
  /// should open on the changes since the latest round (issue #56).
  @ObservationIgnored var snapshotApplied: (() -> Void)?
  /// Whether the store has answered at least once, so ``review`` and ``rounds`` say what it holds.
  private(set) var hasLoaded = false
  /// Called with the paths that have line comments, when they change, so the window shows those files in
  /// full even if they are generated: a collapsed file has no lines for a thread to sit on.
  @ObservationIgnored var lineCommentPathsChanged: ((Set<String>) -> Void)?
  @ObservationIgnored private var lineCommentPaths: Set<String> = []
  @ObservationIgnored private var threadsByID: [CommentID: ThreadModel] = [:]
  /// Where each composer sits after refreshes, by composer.
  @ObservationIgnored private var composerAnchors: [UUID: LineAnchor] = [:]
  /// Stored file versions read so far, by blob id. Only versions of current comments are kept.
  @ObservationIgnored private var storedVersions: [ObjectID: FileContent] = [:]
  /// Anchors already worked out, by what they depend on, so a refresh recomputes only what changed.
  @ObservationIgnored private var anchorCache: [AnchorKey: LineAnchor] = [:]
  /// The re-anchoring pass running now, if any.
  @ObservationIgnored private var anchoring: Task<Void, Never>?
  /// The squeezed lines' hashes of the changed files rule 5 read in earlier passes, by blob. Only files of
  /// the diff on screen are kept, up to ``lineHashesLimit``.
  @ObservationIgnored private var lineHashes: [ObjectID: Reanchoring.LineHashes] = [:]
  /// Something changed while a pass ran, so one more pass follows it.
  @ObservationIgnored private var needsAnotherPass = false
  /// Composers whose comment is saved, waiting for its thread to arrive before they close.
  @ObservationIgnored private var savedComposers: [CommentID: UUID] = [:]
  /// The text each line comment's composer was opened on. The comment keeps that version, so its lines
  /// mean what the reader saw even if the agent edits the file while they type.
  @ObservationIgnored private var composerContents: [UUID: Task<FileContent?, Never>] = [:]
  /// What was typed into composers that were closed without saving, by target, so reopening restores it.
  @ObservationIgnored private var unsavedText: [ComposerModel.Target: String] = [:]
  @ObservationIgnored @Dependency(\.reviewStore) private var connection
  @ObservationIgnored @Dependency(\.agentSessions) private var agentSessions
  @ObservationIgnored @Dependency(\.snapshots) private var snapshots
  @ObservationIgnored @Dependency(\.changesSince) private var changesSinceClient
  @ObservationIgnored @Dependency(\.baseMove) private var baseMove
  @ObservationIgnored @Dependency(\.continuousClock) private var clock
  /// Set in development to a throwaway folder: a push to a session working anywhere else is refused, and the
  /// prompt is copied instead.
  @ObservationIgnored var pushRoot: String? = ProcessInfo.processInfo.environment["DIFFRACTION_PUSH_ROOT"]
    .flatMap { $0.isEmpty ? nil : canonicalPath($0) }
  /// Whether the user allows pushes to agent versions outside each agent's tested range.
  @ObservationIgnored var allowsUntestedVersions: () -> Bool = {
    UserDefaults.standard.bool(forKey: SettingsModel.allowsUntestedAgentVersionsKey)
  }
  /// The send waiting for the user to choose a session.
  @ObservationIgnored private var pendingSend: SendContext?
  /// Lists sessions after a push until the round is picked up, for the delivery state.
  @ObservationIgnored private var deliveryWatch: Task<Void, Never>?

  init(key: ReviewKey) {
    self.key = key
    note.actions = self
  }

  /// Shows this review's threads in a diff, and takes its comment requests.
  func attach(to diff: DiffViewModel) {
    guard diff !== self.diff else { return }
    self.diff = diff
    diff.attachmentProvider = self
    diff.commentRequested = { [weak self] request in self?.commentRequested(request) }
    updateAttachments()
  }

  /// Observes the store until the calling task is cancelled.
  func observe() async {
    do {
      let store = try await connection.store()
      problem = nil
      for try await snapshot in store.observeReview(for: key) {
        apply(snapshot)
      }
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      problem = "Comments are unavailable. \(Self.message(error))"
      logger.error("Review observation ended: \(Self.message(error), privacy: .public)")
    }
  }

  func apply(_ snapshot: ReviewSnapshot) {
    defer {
      hasLoaded = true
      snapshotApplied?()
    }
    let previousBase = review?.base
    let previousSession = review?.agentSession
    review = snapshot.review
    rounds = snapshot.rounds
    tiedSession = snapshot.session
    if let review = snapshot.review {
      if let launchSession {
        // The launching session ties a review that already existed, or one this window just started.
        self.launchSession = nil
        // A launch never replaces the user's choice, which the store also enforces.
        if review.agentTie != .user, review.agentSession != launchSession.id || review.agentTie != .launch {
          Task { await tie(to: launchSession, by: .launch) }
        }
      }
      // Names for the toolbar come from the live list.
      if let session = review.agentSession, session != previousSession, !liveSessions.contains(where: { $0.id == session }) {
        Task { await refreshLiveSessions() }
      }
    }
    if snapshot.review?.base != previousBase {
      baseChanged?(snapshot.review.flatMap { ObjectID(validating: $0.base) })
    }
    var paths = Set<String>()
    for thread in snapshot.threads where thread.comment.scope == .line {
      if let path = thread.comment.path { paths.insert(path) }
    }
    if paths != lineCommentPaths {
      lineCommentPaths = paths
      lineCommentPathsChanged?(paths)
    }
    var models: [ThreadModel] = []
    var byID: [CommentID: ThreadModel] = [:]
    for thread in snapshot.threads {
      let model = threadsByID[thread.id] ?? ThreadModel(thread: thread, actions: self)
      model.update(thread)
      models.append(model)
      byID[thread.id] = model
    }
    threads = models
    threadsByID = byID
    reanchor()
    // A saved comment's composer closes once its thread is there to take its place.
    for (comment, composer) in savedComposers where byID[comment] != nil {
      savedComposers[comment] = nil
      composers.removeAll { $0.id == composer }
      composerAnchors[composer] = nil
    }
    updateAttachments()
  }

  /// The number of comments not yet sent.
  var draftCount: Int { threads.count { $0.comment.isDraft } }

  /// What the sidebar's footer says about the review.
  enum Summary: Equatable {
    case drafts(Int)
    case problem(String)
  }

  var summary: Summary? {
    if let problem { return .problem(problem) }
    return draftCount > 0 ? .drafts(draftCount) : nil
  }

  // MARK: Starting comments

  /// The paths the review's diff shows now. A file outside them, such as one back at the base, has nowhere in
  /// the review for a comment to sit.
  var reviewedPaths: Set<String> {
    Set(diff?.document.files.map(\.path) ?? [])
  }

  /// Shows this review's threads in the changes since a round too, and takes comment requests from them.
  /// Their new side is the code now, as the review's new side is, so a line there is a line of the review.
  func attachChangesSince(_ changesSince: DiffViewModel) {
    guard changesSince !== changesSinceDiff else { return }
    changesSinceDiff = changesSince
    changesSince.attachmentProvider = self
    changesSince.commentRequested = { [weak self, weak changesSince] request in
      self?.commentRequested(request, from: changesSince)
    }
    updateAttachments()
  }

  /// Opens a composer for a request from the diff, or focuses one already open for the same target.
  ///
  /// `source` is the diff the request came from: the review's, or the changes since a round. A line comment
  /// keeps the text it was started on, from that diff.
  func commentRequested(_ request: CommentRequest, from source: DiffViewModel? = nil) {
    if request.target == .review {
      commentOnReview()
      return
    }
    let source = source ?? diff
    let target: ComposerModel.Target =
      switch request.target {
      case .review: .review
      case let .file(path): .file(path: path)
      case let .lines(path, side, lines): .lines(path: path, side: CommentSide(side), lines: lines)
      }
    if let existing = composers.first(where: { $0.target == target }) {
      source?.revealAttachment(Self.attachmentID(existing))
      return
    }
    let composer = ComposerModel(target: target, actions: self)
    composer.text = unsavedText[target] ?? ""
    composers.append(composer)
    if case let .lines(path, side, _) = target, let source {
      composerContents[composer.id] = Self.captureContent(path: path, side: side.diffSide, in: source)
    }
    updateAttachments()
    source?.revealAttachment(Self.attachmentID(composer))
  }

  /// The folders a repository must read for a pinned base: the review's object folder, when the base was
  /// replayed there after a rebase (issue #60), and otherwise none.
  func objectFolders(holding base: ObjectID?) async -> [String] {
    guard let base, let review, let store = await connection.openStore else { return [] }
    let folder = store.objects.directory(for: review)
    return store.objects.contains(base, in: folder) ? [folder.path] : []
  }

  /// The folder of Git LFS content the review's rounds kept, read before the local LFS store (issue #71).
  func lfsFolders() async -> [String] {
    guard let review, let store = await connection.openStore else { return [] }
    return [LFSStore.reviewDirectory(forObjectDirectory: store.objects.directory(for: review).path)]
  }

  /// Moves the review's base after the branch moved onto newer upstream commits, so the review shows only the
  /// agent's changes (issue #60). The observation then reports the new base, which the window pins.
  func checkBaseMoved(in repository: Repository) async {
    guard let review, let base = ObjectID(validating: review.base), repository.pinnedBase == base else { return }
    do {
      let store = try await connection.store()
      let folder = store.objects.directory(for: review)
      // HEAD at each round is the agent's work as the user saw it, never upstream.
      let heads = rounds.compactMap { $0.headCommit.flatMap(ObjectID.init(validating:)) }
      guard let moved = try await Self.movedBase(baseMove, base, repository, folder, review.objectFormat, heads) else {
        return
      }
      try await store.moveBase(of: review.id, to: moved.commit)
      logger.info(
        "Moved the base of \(review.id, privacy: .public) from \(base.short, privacy: .public) to \(moved.commit.short, privacy: .public), after the branch moved onto \(moved.move.upstream, privacy: .public) at \(moved.move.newFork.short, privacy: .public)")
      lastBaseMove = moved
    } catch {
      logger.error("Could not check whether the base moved: \(Self.message(error), privacy: .public)")
    }
  }

  /// The latest move of the review's base in this window, for the footer.
  private(set) var lastBaseMove: MovedBase?

  @concurrent
  private static func movedBase(
    _ client: BaseMoveClient, _ base: ObjectID, _ repository: Repository, _ folder: URL, _ format: ObjectFormat,
    _ reviewedHeads: [ObjectID]
  ) async throws -> MovedBase? {
    try await client.movedBase(base, repository, folder, format, reviewedHeads)
  }

  /// The base the comparison's open review pinned, if the store is open and has one. It does not wait for
  /// the store to open; if it is still opening, the observation reports the base when it arrives.
  func pinnedBase() async -> ObjectID? {
    if let review { return ObjectID(validating: review.base) }
    guard let store = await connection.openStore, let review = try? await store.draftReview(for: key) else {
      return nil
    }
    return ObjectID(validating: review.base)
  }

  // MARK: Sending

  /// True while a send is in flight, so a second press cannot make an empty round.
  private(set) var isSending = false

  /// Whether the user has feedback for the agent: a draft to send, or an open thread to point it at. A reply
  /// to an addressed or resolved thread reopens it, so it counts (issue #36). Without feedback, the toolbar's
  /// Send to Agent becomes Approve.
  var hasFeedback: Bool {
    review != nil && threads.contains { $0.comment.isDraft || $0.comment.status == .open }
  }

  /// Whether the user has feedback the agent has not been sent (issue #46): a draft, or an open thread the
  /// user replied in or reopened after the latest round. A thread that is open only because the agent has not
  /// finished it is already with the agent.
  var hasUnsentFeedback: Bool {
    review != nil
      && threads.contains { $0.comment.isDraft || ($0.comment.status == .open && $0.comment.hasUnsentFollowUp) }
  }

  /// Whether Send to Agent can send now: there is something new for the agent.
  var canSend: Bool { !isSending && hasUnsentFeedback }

  /// Open sent threads with nothing new from the user, which are the agent's to work on or answer.
  private var sentOpenThreads: [ThreadModel] {
    guard !hasUnsentFeedback, rounds.latestSent != nil else { return [] }
    return threads.filter { $0.thread.openForAgent }
  }

  /// Whether the agent has the review and has not finished it: an open sent thread's latest message is the
  /// user's, and the user has nothing new for it. The toolbar then shows Send to Agent disabled, and
  /// Review › Send Again can repeat the latest round's prompt.
  var isWaitingForAgent: Bool {
    sentOpenThreads.contains { $0.thread.replies.last?.author != .agent }
  }

  /// Open sent threads the agent answered and left open, such as with a question, so it is the user's turn
  /// in them: reply to send more, or resolve them. Empty while the user has something new to send.
  var threadsAnsweredByAgent: [CommentID] {
    sentOpenThreads.filter { $0.thread.replies.last?.author == .agent }.map(\.id)
  }

  /// Whether Review › Send Again can deliver the latest round's prompt again: sent threads are open, and
  /// nothing new is drafted.
  var canSendAgain: Bool { !isSending && problem == nil && !sentOpenThreads.isEmpty }

  /// What the inspector's summary says about the agent's turn, such as "sent in round 2, waiting for the
  /// agent" or "the agent answered c3".
  var agentQuestions: [CommentID] { threads.filter { $0.thread.awaitingUser }.map(\.id) }

  var agentStatus: String? {
    var parts: [String] = []
    if isWaitingForAgent, let round = rounds.latestSent { parts.append("sent in round \(round.number), waiting for the agent") }
    if !agentQuestions.isEmpty {
      parts.append("the agent started " + Self.list(agentQuestions.map(\.description)))
    }
    let answered = threadsAnsweredByAgent
    if !answered.isEmpty { parts.append("the agent answered \(Self.list(answered.map(\.description)))") }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }

  /// "c1", "c1 and c2", or "c1, c2, and c3".
  static func list(_ items: [String]) -> String {
    switch items.count {
    case 0: ""
    case 1: items[0]
    case 2: "\(items[0]) and \(items[1])"
    default: items.dropLast().joined(separator: ", ") + ", and " + items[items.count - 1]
    }
  }

  /// Whether the review lets the user approve now: no sent thread is open, and no draft is on a line or file.
  /// A draft review comment goes with the approval as its note. With no review yet, approving starts one, as
  /// a first comment does. The window also needs a diff with changes (``ComparisonWindowModel/canApprove``).
  var canApprove: Bool {
    guard !isSending, problem == nil else { return false }
    return !threads.contains { thread in
      thread.comment.isDraft ? thread.comment.scope != .review : thread.comment.status == .open
    }
  }

  /// "Send to agent": closes a round, which takes the draft comments, and delivers the prompt that points the
  /// agent at the review (see docs/agentic-features.md, "The prompt" and "Live push").
  ///
  /// The prompt is pushed to the review's session, or to the one session working in the worktree. With
  /// several, the user chooses first, and nothing is sent until they do. Anything else copies the prompt.
  ///
  /// An approval closes the round the same way, with the approval's own prompt, and with `notifies` false it
  /// only records the round.
  func sendToAgent(
    _ kind: RoundKind = .feedback, notifies: Bool = true,
    headCommit: @escaping @Sendable () async -> String?,
    unseenChanges: @escaping @Sendable () async -> UnseenChanges = { UnseenChanges() }
  ) async {
    let allowed =
      switch kind {
      case .feedback: canSend
      case .approval: canApprove && Self.hasSomethingToApprove(review: review, diff: diff)
      case .checkpoint: canMarkReviewed
      }
    guard allowed else { return }
    isSending = true
    defer { isSending = false }
    // Approving with no comments yet starts the review, pinning the base on screen, as a first comment does.
    guard let review = await reviewForRound(kind) else { return }
    // The diff the user sent is the one on screen now, and so are the changes it does not show yet.
    let context = SendContext(
      kind: kind, headCommit: headCommit, document: diff?.document, unseenChanges: await unseenChanges())
    // A checkpoint tells no one.
    guard notifies, kind != .checkpoint else {
      await deliver(review, to: nil, context: context)
      return
    }
    let listing = await Self.plan(
      agentSessions, review: review, known: tiedSession, worktree: key.worktree)
    if let live = listing.live { liveSessions = Self.updated(liveSessions, with: live) }
    switch listing.plan {
    case let .choose(sessions):
      pendingSend = context
      sessionChoice = SessionChoice(sessions: sessions, purpose: .send, unlisted: listing.unlisted)
    case let .push(session):
      await deliver(review, to: .push(session), context: context)
    case let .copy(reason):
      await deliver(review, to: .copy(reason), context: context)
    }
  }

  private enum Target {
    case push(LiveSession)
    case copy(CopyReason)
  }

  /// Whether an approval has something to close: a started review, or a diff with changes to start one on.
  private static func hasSomethingToApprove(review: Review?, diff: DiffViewModel?) -> Bool {
    guard let diff else { return false }
    return review != nil || !diff.document.files.isEmpty
  }

  /// The review a round closes: the open one, or for an approval or a checkpoint with none yet, a new one.
  private func reviewForRound(_ kind: RoundKind) async -> Review? {
    if let review { return review }
    guard kind != .feedback, let diff else { return nil }
    do {
      return try await connection.store().startReview(
        for: key, base: diff.document.comparison.base.id, launchedBy: launchSession)
    } catch {
      lastSend = .failed("Could not \(kind == .approval ? "approve" : "mark the code reviewed"). \(Self.message(error))")
      return nil
    }
  }

  // MARK: Changes since, remembered

  /// Whether the review's window last showed "Changes Since My Review" (issue #56).
  var showsChangesSince: Bool { review?.showsChangesSince == true }

  /// Remembers whether the window shows the changes since the latest round. A review not started yet has no
  /// rounds to compare with, so there is nothing to remember.
  func rememberShowsChangesSince(_ shows: Bool) {
    // Compared with the last value asked for, not the stored one, which a quick on and off can outrun.
    guard let review, (rememberedShowsChangesSince ?? review.showsChangesSince) != shows else { return }
    rememberedShowsChangesSince = shows
    let id = review.id
    let previous = rememberWrite
    // One write after another, so the last choice is the one stored.
    rememberWrite = Task {
      await previous?.value
      do {
        try await connection.store().setShowsChangesSince(shows, for: id)
      } catch {
        logger.error("Could not remember changes since for \(id, privacy: .public): \(Self.message(error), privacy: .public)")
      }
    }
  }

  /// The choice last asked to be remembered, and the write storing it.
  @ObservationIgnored private var rememberedShowsChangesSince: Bool?
  @ObservationIgnored private var rememberWrite: Task<Void, Never>?

  // MARK: Marking the code reviewed

  /// Whether the code can be marked reviewed: the diff has loaded, and the review has started or the diff has
  /// changes to start one on. Open threads and drafts do not stop it; they wait for the next send.
  var canMarkReviewed: Bool {
    guard !isSending, problem == nil else { return false }
    return Self.hasSomethingToApprove(review: review, diff: diff)
  }

  /// The checkpoint that can be taken back: the latest round, while the review's comments are as they were
  /// when it was made, with no comment, reply, edit, status change, or deletion since. The store checks the
  /// same before it deletes it.
  var undoableCheckpoint: Round? {
    guard !isSending, let round = rounds.last, round.checkpoint, let state = round.checkpointState,
      ReviewThread.state(of: threads.map(\.thread)) == state
    else { return nil }
    return round
  }

  /// Takes back the latest checkpoint, so changes since start from the round before it again.
  func undoMarkReviewed() async {
    guard let round = undoableCheckpoint else { return }
    isSending = true
    defer { isSending = false }
    do {
      let removedReview = try await connection.store().undoCheckpoint(round.id)
      rounds.removeAll { $0.id == round.id }
      if removedReview { logger.info("Undoing round \(round.number) removed the review it had started") }
      logger.info("Undid checkpoint round \(round.number)")
      lastSend = .checkpointUndone(round: round.number, removedReview: removedReview)
    } catch {
      lastSend = .failed("Could not undo round \(round.number). \(Self.message(error))")
    }
  }

  /// Review › Send Again: delivers the latest round's prompt again, pushed or copied as Send does, without
  /// closing a new round (issue #46). For an agent that missed the push, or a session that was restarted.
  func sendAgain() async {
    guard canSendAgain, let review, let round = rounds.latestSent else { return }
    isSending = true
    defer { isSending = false }
    let context = SendContext(kind: round.approved ? .approval : .feedback, repeating: round)
    let listing = await Self.plan(agentSessions, review: review, known: tiedSession, worktree: key.worktree)
    if let live = listing.live { liveSessions = Self.updated(liveSessions, with: live) }
    switch listing.plan {
    case let .choose(sessions):
      pendingSend = context
      sessionChoice = SessionChoice(sessions: sessions, purpose: .send, unlisted: listing.unlisted)
    case let .push(session):
      await deliver(review, to: .push(session), context: context)
    case let .copy(reason):
      await deliver(review, to: .copy(reason), context: context)
    }
  }

  /// What a send reads at the moment it closes the round.
  struct SendContext: Sendable {
    var kind: RoundKind = .feedback
    /// The round Send Again repeats. Nil for a send that closes a new round.
    var repeating: Round?
    /// HEAD at the moment the round closes, since the agent may have committed since the window loaded.
    var headCommit: @Sendable () async -> String? = { nil }
    /// The document on screen when the user sent the review.
    var document: DiffDocument?
    /// What changed after that document was computed.
    var unseenChanges = UnseenChanges()
  }

  /// Closes the round with a snapshot of the diff on screen, then pushes the prompt or copies it. A failed
  /// push copies it. With no target, the round is only recorded. Send Again closes no round: it delivers the
  /// repeated round's prompt, and records how it went this time.
  private func deliver(_ review: Review, to target: Target?, context: SendContext) async {
    let approval = context.kind == .approval
    let again = context.repeating != nil
    do {
      let store = try await connection.store()
      let round: Round
      if let repeating = context.repeating {
        round = repeating
      } else {
        let head = await context.headCommit()
        var roundRecord = await snapshot(of: context.document, for: review, in: store)
        roundRecord.changedAfterViewing = context.unseenChanges.paths
        roundRecord.changedAfterViewingUnknown = context.unseenChanges.mayIncludeOthers
        if case let .push(session)? = target { roundRecord.agentBusy = session.status.map { $0 == "busy" } }
        switch context.kind {
        case .feedback: round = try await store.send(review.id, headCommit: head, record: roundRecord)
        case .approval:
          if case let .commit(commit)? = context.document?.comparison.head {
            roundRecord.approvedCommit = commit.rawValue
          }
          round = try await store.approve(review.id, headCommit: head, record: roundRecord)
        case .checkpoint: round = try await store.markReviewed(review.id, headCommit: head, record: roundRecord)
        }
        // The observation brings the round too, but changes since compare with it at once.
        if !rounds.contains(where: { $0.id == round.id }) { rounds.append(round) }
      }
      if context.kind == .checkpoint {
        logger.info("Marked round \(round.number) of \(review.id, privacy: .public) reviewed")
        lastSend = .markedReviewed(round: round.number)
        return
      }
      let sent = try await store.threads(in: review.id, includingDrafts: false)
      // A pushed prompt is worded for the session's agent.
      let agent: AgentKind? = if case let .push(session)? = target { session.agent } else { nil }
      let prompt: String
      if approval {
        // Review comments sent with the approval are its notes.
        let notes = sent.filter { $0.comment.roundID == round.id && $0.comment.scope == .review }.map(\.id)
        prompt = AgentPrompt.approval(
          round: round, comparison: key.comparison, notes: notes, agent: agent)
      } else {
        // The first send after a checkpoint says the code up to it was already reviewed.
        let checkpoint = AgentPrompt.checkpoint(before: round, in: try await store.rounds(of: review.id))
        prompt = AgentPrompt.text(
          review: review.id, openComments: sent.count { $0.openForAgent }, checkpoint: checkpoint,
          agent: agent)
      }
      guard let target else {
        logger.info("Approved round \(round.number) of \(review.id, privacy: .public) without notifying the agent")
        lastSend = .approvedQuietly(round: round.number)
        return
      }
      let reason: CopyReason
      switch target {
      case let .copy(copyReason):
        reason = copyReason
      case let .push(session):
        let result = await Self.push(
          prompt, to: session, store: store, client: agentSessions, allowsUntestedVersions: allowsUntestedVersions(),
          pushRoot: pushRoot)
        switch result {
        case .success:
          logger.info("Pushed round \(round.number) of \(review.id, privacy: .public)\(again ? " again" : "") to session \(session.id, privacy: .public)")
          await record(.pushed, of: round, to: session.id, in: store)
          lastSend = .pushed(round: round.number, session: Self.displayName(session), approval: approval, again: again)
          watchDelivery(session)
          return
        case let .failure(copyReason):
          logger.info("Copying round \(round.number) instead of pushing: \(copyReason.explanation, privacy: .public)")
          reason = copyReason
        }
      }
      copyPrompt(prompt)
      await record(.copied, of: round, to: nil, in: store)
      lastSend = .copied(round: round.number, prompt: prompt, reason: reason, approval: approval, again: again)
    } catch {
      let action: String =
        switch context.kind {
        case _ where again: "send the review again"
        case .feedback: "send the review"
        case .approval: "approve"
        case .checkpoint: "mark the code reviewed"
        }
      lastSend = .failed("Could not \(action). \(Self.message(error))")
    }
  }

  /// The snapshot of the diff on screen, written into the review's object folder before the round's row (see
  /// docs/agentic-features.md, "Snapshots"). A send never waits or retries for it: if it cannot be written,
  /// the round is sent without it and says why.
  private func snapshot(
    of document: DiffDocument?, for review: Review, in store: ReviewStore
  ) async -> ReviewStore.RoundRecord {
    guard let diff, let document else { return ReviewStore.RoundRecord(snapshotProblem: "The diff had not loaded.") }
    let texts = await Self.newSides(of: document, in: diff)
    let request = SnapshotRequest(
      document: document, repository: diff.repository, texts: texts,
      objectDirectory: store.objects.directory(for: review), format: review.objectFormat)
    let started = ContinuousClock.now
    do {
      let result = try await Self.capture(snapshots, request)
      logger.info(
        "Snapshot \(result.tree.short, privacy: .public) of \(document.files.count) files: \(result.objectsWritten) objects written, \(result.contentNotKept.count) not kept, \((ContinuousClock.now - started).description, privacy: .public)")
      return ReviewStore.RoundRecord(snapshot: result)
    } catch {
      logger.error("Could not record the snapshot: \(Self.message(error), privacy: .public)")
      return ReviewStore.RoundRecord(snapshotProblem: Self.message(error))
    }
  }

  /// The new side of each changed text file, as the diff shows it, loading what has not loaded. Unchanged
  /// sides, such as a pure rename's, are in the base already.
  private static func newSides(of document: DiffDocument, in diff: DiffViewModel) async -> [String: FileContent] {
    var texts: [String: FileContent] = [:]
    for file in document.files {
      // A cancelled caller checks once this returns.
      if Task.isCancelled { break }
      guard case .text = file.content, let new = file.new, let blob = new.blob, blob != file.old?.blob,
        !new.mode.isSubmodule
      else { continue }
      if let content = await diff.content(of: file, side: .new, in: document), content.id == blob {
        texts[new.path] = content
      }
    }
    return texts
  }

  @concurrent
  private static func capture(_ client: SnapshotClient, _ request: SnapshotRequest) async throws -> SnapshotResult {
    try await client.capture(request)
  }

  // MARK: Changes since

  /// What the changes since are counted from: the reader's choice in this window, or the latest round.
  var changesSincePoint: ChangesSincePoint? {
    switch chosenPoint {
    // The store fills in an older round's base when the review's first moves, so the round is read afresh.
    case let .round(chosen)?: .round(rounds.first { $0.id == chosen.id } ?? chosen)
    case .commit?: chosenPoint
    case nil: rounds.last.map { .round($0) }
    }
  }

  /// Whether the changes since are counted from something other than the latest round.
  var hasChosenPoint: Bool { chosenPoint != nil }

  /// Counts the changes since from `point`, until a new round is recorded.
  func countChangesSince(_ point: ChangesSincePoint) {
    chosenPoint = point.id == rounds.last.map { .round($0.id) } ? nil : point
  }

  /// A new round starts the next comparison fresh, and a round that was undone can no longer be compared with.
  private func roundsDidChange(from old: [Round]) {
    guard let chosenPoint else { return }
    let isNew = (rounds.last?.number ?? 0) > (old.last?.number ?? 0)
    let isGone = chosenPoint.round.map { chosen in !rounds.contains { $0.id == chosen.id } } ?? rounds.isEmpty
    if isNew || isGone { self.chosenPoint = nil }
  }

  /// The diff from a round's snapshot, or a commit, to the diff on screen now, snapshotted the way a send does.
  func changesSince(_ point: ChangesSincePoint, previous: DiffDocument?, showsUpstream: Bool = false) async throws
    -> ChangesSince
  {
    guard let diff, let review else { throw ChangesSinceError.noReview }
    let store = try await connection.store()
    let document = diff.document
    let texts = await Self.newSides(of: document, in: diff)
    // Reading every changed file can take a while, and the comparison may have been given up on meanwhile.
    try Task.checkCancellation()
    let request = ChangesSinceRequest(
      point: point,
      current: SnapshotRequest(
        document: document, repository: diff.repository, texts: texts,
        objectDirectory: store.objects.directory(for: review), format: review.objectFormat),
      previous: previous,
      // A round before the base moved was built on the base it had then, and the diff on screen is on the
      // base it is pinned to now (issue #60).
      roundBase: ObjectID(validating: point.round?.base ?? review.base), currentBase: document.comparison.base.id,
      showsUpstream: showsUpstream)
    return try await Self.loadChangesSince(changesSinceClient, request)
  }

  @concurrent
  private static func loadChangesSince(_ client: ChangesSinceClient, _ request: ChangesSinceRequest) async throws
    -> ChangesSince
  {
    try await client.load(request)
  }

  /// Records how a round was delivered. The round is sent either way, so a failure is only logged.
  private func record(_ delivery: Delivery, of round: Round, to session: String?, in store: ReviewStore) async {
    do {
      try await store.recordDelivery(delivery, of: round.id, to: session)
    } catch {
      logger.error("Could not record the delivery of round \(round.number): \(Self.message(error), privacy: .public)")
    }
  }

  /// The rounds for the inspector, newest first.
  var roundSummaries: [RoundSummary] {
    rounds.reversed().map { round in
      let delivery: String
      switch round.delivery {
      case .pushed?: delivery = "Pushed to \(round.deliveredTo.map(displayName(forSession:)) ?? "a session")"
      case .copied?: delivery = "Prompt copied"
      // Approve Without Notifying records the round and tells no one, and a checkpoint sends nothing.
      case nil: delivery = round.checkpoint ? "Nothing sent" : round.approved ? "Agent not told" : "Sent"
      }
      let pickedUp = round.pickedUpAt.map { time in
        let who = round.pickedUpBy.map(displayName(forSession:)) ?? "an agent"
        return "Picked up by \(who) at \(time.formatted(.dateTime.hour().minute()))"
      }
      let comments = threads.count { $0.comment.roundID == round.id }
      return RoundSummary(
        number: round.number, sentAt: round.sentAt, delivery: delivery, pickedUp: pickedUp, commentCount: comments,
        notes: Self.notes(for: round), approved: round.approved, checkpoint: round.checkpoint, roundID: round.id)
    }
  }

  /// What a round's snapshot means for "changes since" (see docs/agentic-features.md, "Consistency").
  static func notes(for round: Round) -> [String] {
    var notes: [String] = []
    let sent = round.checkpoint ? "marked it reviewed" : "sent"
    if round.agentBusy == true { notes.append(busyNote) }
    let unseen = round.changedAfterViewing.count
    if round.changedAfterViewingUnknown {
      notes.append(
        unseen > 0
          ? "\(unseen) or more files changed after you last looked, before you \(sent)."
          : "Files may have changed after you last looked, before you \(sent).")
    } else if unseen > 0 {
      notes.append("\(unseen == 1 ? "1 file" : "\(unseen) files") changed after you last looked, before you \(sent).")
    }
    if !round.contentNotKept.isEmpty {
      notes.append("Content not kept: \(round.contentNotKept.joined(separator: ", ")).")
    }
    if let problem = round.snapshotProblem {
      notes.append("The diff you \(round.checkpoint ? "marked reviewed" : "sent") could not be recorded. \(problem)")
    } else if round.snapshotTree == nil {
      notes.append("Sent before Diffraction recorded rounds' diffs.")
    }
    return notes
  }

  static let busyNote = "The agent was still working when you sent this. Its later edits appear under Changes since."

  /// Whether the agent was working when the latest round was sent.
  var lastRoundAgentWasBusy: Bool { rounds.latestSent?.agentBusy == true }

  /// Where the latest round stands, if it was pushed.
  var deliveryState: DeliveryState? {
    guard let round = rounds.latestSent, round.delivery == .pushed else { return nil }
    if round.pickedUpAt != nil { return .pickedUp }
    if let session = round.deliveredTo, liveSessions.first(where: { $0.id == session })?.isWaitingOnPermission == true {
      return .waitingOnPermission
    }
    return .sent
  }

  /// How often the delivery state is checked after a push, and for how long.
  static let deliveryPollInterval: Duration = .seconds(3)
  static let deliveryPolls = 200

  /// Lists sessions every few seconds until the round is picked up, so a permission prompt shows. It gives up
  /// after ten minutes, and a later send starts it again.
  private func watchDelivery(_ session: LiveSession) {
    deliveryWatch?.cancel()
    let directories = session.configDirectory.map { [session.agent: $0] } ?? [:]
    let client = agentSessions
    let clock = clock
    deliveryWatch = Task { [weak self] in
      for _ in 0..<Self.deliveryPolls {
        do {
          try await clock.sleep(for: Self.deliveryPollInterval)
        } catch {
          return
        }
        guard let self, let state = self.deliveryState, state != .pickedUp else { return }
        let listing = await Self.list(client, configDirectories: directories)
        if listing.failures[session.agent] == nil { self.liveSessions = Self.updated(self.liveSessions, with: listing) }
      }
    }
  }

  // MARK: Choosing the session

  /// What the toolbar says about where Send goes.
  var targetDescription: String {
    guard let review else { return launchSession.map { displayName(forSession: $0.id) } ?? "Agent Session" }
    if review.agentTie == .user && review.agentSession == nil { return "Copy Prompt" }
    if let session = review.agentSession { return displayName(forSession: session) }
    return "Any Session Here"
  }

  /// The session the review is tied to, or will be once it exists, with its agent and the configuration folder
  /// it runs under. A session Diffraction has no record of is taken to be Claude Code's.
  var session: SessionEnvironment? {
    if let id = review?.agentSession { return tiedSession?.id == id ? tiedSession?.environment : SessionEnvironment(id: id) }
    return launchSession
  }

  /// The agent of the session Send goes to, when one is chosen and known.
  var targetAgent: AgentKind? {
    guard let session else { return nil }
    return liveSessions.first { $0.id == session.id }?.agent ?? session.agent
  }

  /// Whether the session has not been listed, so it is known only by its id.
  var needsSessionName: Bool {
    session.map { session in !liveSessions.contains { $0.id == session.id } } ?? false
  }

  /// Live sessions listed for several windows at once, for their names. A name already known stays, because a
  /// session that ended is no longer listed.
  func liveSessionsListed(_ sessions: [LiveSession]) {
    if needsSessionName { liveSessions = sessions }
  }

  /// A session's name from the live list, or the start of its id.
  func displayName(forSession id: String) -> String {
    liveSessions.first { $0.id == id }.map(Self.displayName) ?? "Session \(id.prefix(8))"
  }

  static func displayName(_ session: LiveSession) -> String {
    session.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Session \(session.id.prefix(8))"
  }

  /// The toolbar's session button and the Review menu: offers the sessions working in the worktree.
  func chooseSessionTapped() async {
    guard review != nil else { return }
    let listing = await Self.list(agentSessions, configDirectories: Self.directories(of: tiedSession))
    liveSessions = Self.updated(liveSessions, with: listing)
    let sessions = await Self.candidates(listing.sessions, worktree: key.worktree)
    if sessions.isEmpty, let problem = listing.problem {
      sessionChoice = SessionChoice(sessions: [], purpose: .change, problem: problem)
    } else {
      sessionChoice = SessionChoice(sessions: sessions, purpose: .change, unlisted: listing.problem)
    }
  }

  /// The user chose a session in the sheet, or with `nil`, to copy the prompt. The review keeps the choice,
  /// and a send that waited for it goes ahead.
  func sessionChosen(_ session: LiveSession?) async {
    guard let choice = sessionChoice, let review else { return }
    // Taken before the first suspension, so the sheet's dismissal cannot lose the send that waited.
    let context = choice.purpose == .send ? pendingSend : nil
    sessionChoice = nil
    pendingSend = nil
    let environment = session.map {
      SessionEnvironment(agent: $0.agent, id: $0.id, socketPath: $0.socketPath, configDirectory: $0.configDirectory)
    }
    await tie(to: environment, by: .user)
    guard let context, context.repeating != nil ? canSendAgain : context.kind == .feedback ? canSend : canApprove
    else { return }
    isSending = true
    defer { isSending = false }
    let target: Target = session.map { .push($0) } ?? .copy(.userChoseCopy)
    await deliver(review, to: target, context: context)
  }

  /// The user chose to let each send match sessions by directory again.
  func automaticSessionChosen() async {
    sessionChoice = nil
    pendingSend = nil
    await tie(to: nil, by: nil)
  }

  /// The user closed the sheet. A send that waited for it sends nothing.
  func sessionChoiceCancelled() {
    sessionChoice = nil
    pendingSend = nil
  }

  /// The session that ran `diffraction` for this window. The review is tied to it once it exists.
  func sessionLaunched(_ session: SessionEnvironment) {
    if review != nil {
      Task { await tie(to: session, by: .launch) }
    } else {
      launchSession = session
    }
  }

  private func tie(to session: SessionEnvironment?, by tie: AgentTie?) async {
    guard let review else { return }
    do {
      try await connection.store().tie(review.id, to: session, by: tie)
    } catch {
      lastSend = .failed("Could not change the review's session. \(Self.message(error))")
    }
  }

  private func refreshLiveSessions() async {
    let listing = await Self.list(agentSessions, configDirectories: Self.directories(of: tiedSession))
    liveSessions = Self.updated(liveSessions, with: listing)
  }

  /// The live sessions after a listing. An agent that could not be listed keeps the sessions listed for it
  /// before, so the tied session keeps its name; every other agent's are replaced.
  nonisolated static func updated(
    _ earlier: [LiveSession], with listing: AgentSessionsClient.Listing
  ) -> [LiveSession] {
    let listed = Set(listing.sessions.map(\.id))
    return listing.sessions + earlier.filter { listing.failures[$0.agent] != nil && !listed.contains($0.id) }
  }

  // With approachable concurrency, a client's nonisolated async closure runs on its caller's actor. These keep
  // listing, parsing, and socket writes off the main actor.

  @concurrent
  private static func list(
    _ client: AgentSessionsClient, configDirectories: [AgentKind: String]
  ) async -> AgentSessionsClient.Listing {
    await client.listAll(configDirectories: configDirectories)
  }

  /// The configuration folder a known session runs under, for listing its agent's sessions there.
  nonisolated private static func directories(of session: AgentSession?) -> [AgentKind: String] {
    guard let session, let directory = session.configDirectory else { return [:] }
    return [session.agent: directory]
  }

  /// The sessions working in the worktree. Looking for nested repositories reads the disk.
  @concurrent
  private static func candidates(_ live: [LiveSession], worktree: String) async -> [LiveSession] {
    DeliveryPlan.candidates(live: live, worktree: canonicalPath(worktree))
  }

  /// Picks where a send goes. Every agent's sessions are listed, the tied session's agent under its
  /// configuration folder, and under the default if that finds nothing here.
  ///
  /// An agent that cannot be listed hides none of the others' sessions. But if it is the tied session's agent,
  /// the prompt is copied, because whether that session is still live cannot be told.
  @concurrent
  private static func plan(
    _ client: AgentSessionsClient, review: Review, known: AgentSession?, worktree: String
  ) async -> (plan: DeliveryPlan, live: AgentSessionsClient.Listing?, unlisted: String?) {
    if review.agentTie == .user && review.agentSession == nil { return (.copy(.userChoseCopy), nil, nil) }
    let worktree = canonicalPath(worktree)
    let directories = directories(of: known)
    var listing = await client.listAll(configDirectories: directories)
    if !directories.isEmpty, DeliveryPlan.candidates(live: listing.sessions, worktree: worktree).isEmpty {
      listing = await client.listAll()
    }
    if let problem = listing.problem {
      let tiedAgentUnlisted = review.agentSession != nil && known.map { listing.failures[$0.agent] != nil } ?? true
      if listing.failures.count == AgentKind.allCases.count || tiedAgentUnlisted {
        return (.copy(.sessionsUnavailable(problem)), nil, nil)
      }
    }
    var plan = DeliveryPlan.plan(
      tiedSession: review.agentSession, tie: review.agentTie, live: listing.sessions, worktree: worktree)
    // An agent that could not be listed may have a session here, so the footer says so.
    if plan == .copy(.noSession), let problem = listing.problem { plan = .copy(.sessionsUnavailable(problem)) }
    return (plan, listing, listing.problem)
  }

  /// Pushes a prompt to a session, the agent's way, or says why it was not pushed.
  @concurrent
  private static func push(
    _ prompt: String, to session: LiveSession, store: ReviewStore, client: AgentSessionsClient,
    allowsUntestedVersions: Bool, pushRoot: String?
  ) async -> Result<Void, CopyReason> {
    let known = try? await store.agentSession(session.id)
    let installed = session.version == nil ? await client.installedVersion(session.agent) : nil
    switch DeliveryPlan.route(
      for: session, known: known, installedVersion: installed, allowsUntestedVersions: allowsUntestedVersions,
      pushRoot: pushRoot)
    {
    case let .failure(reason):
      return .failure(reason)
    case let .success(route):
      do {
        // A Claude Code socket must belong to the session's process, whether it came from the registry or was
        // recorded.
        try await client.push(prompt, route)
        return .success(())
      } catch {
        return .failure(.pushFailed(message(error)))
      }
    }
  }

  /// Shows a thread in the diff, expanded, as a click in the inspector does. An outdated thread has no place
  /// in the diff, so nothing moves.
  func jump(to thread: ThreadModel) {
    guard !thread.isOutdated else { return }
    thread.isCollapsed = false
    diff?.revealAttachment(Self.attachmentID(thread))
  }

  /// The text the diff shows now for a side of a file. It is almost always loaded, since the reader sees
  /// it. Otherwise it loads as this document showed it, so a refresh during the load changes nothing.
  private static func captureContent(path: String, side: DiffSide, in diff: DiffViewModel) -> Task<FileContent?, Never> {
    let document = diff.document
    guard let index = document.files.firstIndex(where: { $0.path == path }) else { return Task { nil } }
    if let content = diff.loadedContent(file: index, side: side) { return Task { content } }
    let file = document.files[index]
    return Task { await diff.content(of: file, side: side, in: document) }
  }

  // MARK: Unsaved comments

  /// A comment typed but not saved, which a send or an approval would leave out (issue #61).
  struct UnsavedComment {
    enum Kind: Equatable {
      /// An open composer for a new comment.
      case new
      case reply
      case edit
      /// Text kept from a composer closed with Escape, which comes back when the same comment is started.
      case keptFromEscape
    }

    var kind: Kind
    /// Where it is, such as "a reply in c4" or "a new comment on Foo.swift, line 12".
    var description: String
    /// Shows it and puts the keys in it.
    var reveal: @MainActor () -> Void
  }

  /// Every comment typed into this window and not saved, in the order the alert lists them: composers, then
  /// replies and edits by thread, then text kept from composers closed with Escape.
  var unsavedComments: [UnsavedComment] {
    var unsaved: [UnsavedComment] = []
    for composer in composers where composer.hasUnsavedText {
      unsaved.append(
        UnsavedComment(kind: .new, description: "a new \(Self.describe(composer.target))") { [weak self, weak composer] in
          guard let self, let composer else { return }
          self.reveal(Self.attachmentID(composer))
          composer.requestFocus()
        })
    }
    // A note being saved has left its field, and is not a draft yet.
    if note.hasUnsavedText || note.isSaving {
      unsaved.append(UnsavedComment(kind: .new, description: "a note in the inspector") { [weak self] in self?.commentOnReview() })
    }
    for thread in threads {
      if thread.hasUnsavedEdit {
        unsaved.append(UnsavedComment(kind: .edit, description: "an edit of \(thread.id)") { [weak self, weak thread] in
          guard let self, let thread else { return }
          thread.requestFocus(.edit)
          self.reveal(Self.attachmentID(thread))
        })
      }
      if thread.hasUnsavedReply {
        unsaved.append(UnsavedComment(kind: .reply, description: "a reply in \(thread.id)") { [weak self, weak thread] in
          guard let self, let thread else { return }
          thread.requestFocus(.reply)
          self.reveal(Self.attachmentID(thread))
        })
      }
    }
    let open = Set(composers.map(\.target))
    let kept = unsavedText.filter { !open.contains($0.key) && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    for target in kept.keys.sorted(by: { Self.describe($0) < Self.describe($1) }) {
      unsaved.append(
        UnsavedComment(kind: .keptFromEscape, description: "a closed \(Self.describe(target))") { [weak self] in
          self?.reopen(target)
        })
    }
    return unsaved
  }

  /// A comment's target as the alert names it, such as "comment on Foo.swift, line 12".
  static func describe(_ target: ComposerModel.Target) -> String {
    switch target {
    case .review: "review comment"
    case let .file(path): "comment on \(path)"
    case let .lines(path, _, lines):
      lines.count == 1
        ? "comment on \(path), line \(lines.lowerBound)"
        : "comment on \(path), lines \(lines.lowerBound)\u{2013}\(lines.upperBound)"
    }
  }

  /// Scrolls whichever diff shows to an attachment.
  private func reveal(_ id: String) {
    diff?.revealAttachment(id)
    changesSinceDiff?.revealAttachment(id)
  }

  /// Opens the composer for a comment closed with Escape, with its text, where the reader is.
  private func reopen(_ target: ComposerModel.Target) {
    // The changes since a round have no old side, so an old-side comment opens in the review's diff.
    var source = changesSinceDiff ?? diff
    if case .lines(_, .old, _) = target { source = diff }
    let request: CommentRequest.Target =
      switch target {
      case .review: .review
      case let .file(path): .file(path: path)
      case let .lines(path, side, lines): .lines(path: path, side: side.diffSide, lines: lines)
      }
    let path: String? =
      switch target {
      case .review: nil
      case let .file(path), let .lines(path, _, _): path
      }
    let fileIndex = path.flatMap { path in source?.document.files.firstIndex { $0.path == path } }
    commentRequested(CommentRequest(target: request, fileIndex: fileIndex), from: source)
  }

  /// Starts a comment on the whole review: puts the keys in the inspector's note field, opening the inspector if
  /// it is closed. The diff stays where it is (issue #76).
  func commentOnReview() {
    showNoteField?()
    note.requestFocus()
  }

  // MARK: Attachments

  static func attachmentID(_ thread: ThreadModel) -> String { "thread-\(thread.id.rawValue)" }
  static func attachmentID(_ composer: ComposerModel) -> String { "composer-\(composer.id.uuidString)" }

  private func updateAttachments() {
    placeFileComments()
    var attachments: [InlineAttachment] = []
    for thread in threads {
      guard let placement = placement(of: thread) else { continue }
      attachments.append(InlineAttachment(id: Self.attachmentID(thread), placement: placement))
    }
    for composer in composers {
      attachments.append(InlineAttachment(id: Self.attachmentID(composer), placement: placement(of: composer)))
    }
    // Threads already there when the window opens show above the first file. One added later, such as from the
    // note field, leaves the diff where the reader has it.
    diff?.setAttachments(attachments, keepingPlace: hasLoaded)
    let renamedPaths = Dictionary(
      uniqueKeysWithValues: threads.filter { $0.comment.scope == .file }.map { (Self.attachmentID($0), $0.anchor?.path) })
    // The changes since a round have the review's new side, but their old side is the round's, not the base.
    changesSinceDiff?.setAttachments(
      attachments.compactMap { attachment in
        if case .line(_, .old, _) = attachment.placement { return nil }
        var attachment = attachment
        attachment.renamedPath = renamedPaths[attachment.id] ?? nil
        return attachment
      }, keepingPlace: hasLoaded)
  }

  /// Works out whether each file comment's file is in the diff on screen, following a rename. One whose file is
  /// not is outdated until the file comes back (issue #77).
  private func placeFileComments() {
    guard let document = diff?.document else { return }
    for thread in threads where thread.comment.scope == .file {
      guard let path = thread.comment.path else { continue }
      var anchor = LineAnchor.outdated(after: 0)
      if let file = document.fileIndex(following: path, side: .new) {
        let now = document.files[file].path
        anchor = LineAnchor(status: .current, lines: nil, path: now == path ? nil : now)
      }
      if thread.anchor != anchor { thread.anchor = anchor }
    }
  }

  /// Gives the keys back to whichever diff shows, after a comment is saved or closed.
  private func focusDiffs() {
    diff?.focusDiff()
    changesSinceDiff?.focusDiff()
  }

  /// Where a thread sits: below its last line as re-anchored, below its file's header, or above the first
  /// file. An outdated thread has no place in the diff, and shows only in the inspector.
  private func placement(of thread: ThreadModel) -> InlineAttachment.Placement? {
    let comment = thread.comment
    switch comment.scope {
    case .review: return .top
    // Each diff finds the file itself, following a rename, and hides the thread while the file is not in it.
    case .file: return comment.path.map { .file(path: $0) }
    case .line:
      guard let path = comment.path, let side = comment.side, let lines = comment.lines else { return nil }
      // Until it is placed, a comment shows only in the inspector.
      guard !thread.isPlacementPending else { return nil }
      if let anchor = thread.anchor {
        guard let current = anchor.lines else { return nil }
        // Rule 5 can move a comment to another file.
        return .line(path: anchor.path ?? path, side: side.diffSide, line: current.upperBound)
      }
      return .line(path: path, side: side.diffSide, line: lines.upperBound)
    }
  }

  /// A composer is never removed by a refresh. If its lines go, it stays where they were.
  private func placement(of composer: ComposerModel) -> InlineAttachment.Placement {
    switch composer.target {
    case .review: return .top
    case let .file(path): return .file(path: path)
    case let .lines(path, side, lines):
      let anchor = composerAnchors[composer.id]
      let line = anchor?.lines?.upperBound ?? anchor?.deletionSite.map { max(1, $0) } ?? lines.upperBound
      return .line(path: anchor?.path ?? path, side: side.diffSide, line: line)
    }
  }

  // MARK: Re-anchoring

  /// Call after the diff shows a new document, such as after a live refresh.
  func documentDidChange() {
    // File comments need no text, so they do not wait for a re-anchoring pass.
    updateAttachments()
    reanchor()
  }

  private struct AnchorKey: Hashable {
    var version: ObjectID
    var lines: ClosedRange<Int>
    /// The current text's blob, or nil when the file is not in the diff.
    var current: ObjectID?
  }

  /// How long one pass may take. Comments it has not placed by then are marked not placed yet, rather than
  /// holding up the threads it has placed, and the next pass tries them again (issue #62).
  static let reanchorBudget: Duration = .seconds(5)
  /// The most memory rule 5 keeps for the changed files' hashes between passes, which is a few bytes a line.
  /// The files beyond it are read again each time rule 5 runs.
  static let lineHashesLimit = 64 * 1024 * 1024

  /// Works out where every line comment and composer sits in the document on screen, off the main actor,
  /// then moves their views.
  ///
  /// A running pass is never cancelled, so an agent that writes continuously cannot starve it. Changes that
  /// arrive meanwhile run one more pass when it finishes, as live refresh does. Each pass has a time budget,
  /// ``reanchorBudget``.
  private func reanchor() {
    guard anchoring == nil else {
      needsAnotherPass = true
      return
    }
    needsAnotherPass = false
    guard let diff else { return }
    let review = self.review
    // Comments written against the same version of the same side share one line map.
    var groups: [AnchorGroupKey: [(CommentID, ClosedRange<Int>)]] = [:]
    for thread in threads where thread.comment.scope == .line {
      let comment = thread.comment
      guard let path = comment.path, let side = comment.side, let lines = comment.lines,
        let version = comment.fileVersion.flatMap({ ObjectID(validating: $0) })
      else { continue }
      groups[AnchorGroupKey(version: version, path: path, side: side), default: []].append((comment.id, lines))
    }
    let lineComposers = composers.compactMap { composer -> (UUID, String, CommentSide, ClosedRange<Int>)? in
      guard case let .lines(path, side, lines) = composer.target else { return nil }
      return (composer.id, path, side, lines)
    }
    guard !groups.isEmpty || !lineComposers.isEmpty else { return }
    let budget = TimeBudget(Self.reanchorBudget, clock: clock)
    let commentCount = groups.values.reduce(0) { $0 + $1.count }
    let activity = ActivityLog.shared.begin(
      "re-anchoring \(commentCount) comments in \(URL(fileURLWithPath: diff.repository.topLevel).lastPathComponent)")
    anchoring = Task {
      defer { ActivityLog.shared.end(activity) }
      var anchors: [CommentID: LineAnchor] = [:]
      /// Comments the budget ran out before.
      var unplaced: Set<CommentID> = []
      /// Whether this pass worked out something a later pass can reuse: an anchor or a file's hashes.
      var madeProgress = false
      var elsewhereCandidates: [(CommentID, ClosedRange<Int>, FileContent, String)] = []
      var cache: [AnchorKey: LineAnchor] = [:]
      var versions: [ObjectID: FileContent] = [:]
      for (group, comments) in groups {
        if let kept = storedVersions[group.version] { versions[group.version] = kept }
        guard !budget.isSpent() else {
          unplaced.formUnion(comments.map(\.0))
          continue
        }
        let current = await currentContent(path: group.path, side: group.side, in: diff)
        var pending: [(CommentID, ClosedRange<Int>)] = []
        for (id, lines) in comments {
          let key = AnchorKey(version: group.version, lines: lines, current: current?.id)
          if let known = anchorCache[key] ?? cache[key] {
            anchors[id] = known
            cache[key] = known
          } else {
            pending.append((id, lines))
          }
        }
        guard !pending.isEmpty else { continue }
        var stored = versions[group.version]
        if stored == nil, let review { stored = await Self.readVersion(group.version, of: review, connection: connection) }
        guard let stored else {
          // Without the version it was written against, a comment cannot be placed surely.
          for (id, _) in pending { anchors[id] = .outdated(after: 0) }
          continue
        }
        versions[group.version] = stored
        let placed = await Self.anchor(pending, in: stored, to: current)
        let renamed = renamedPath(of: group.path, side: group.side, in: diff)
        for (id, lines) in pending {
          guard var result = placed[id] else { continue }
          if let renamed, result.anchor.status != .outdated { result.anchor.path = renamed }
          anchors[id] = result.anchor
          if result.mightHaveMoved, group.side == .new {
            // Rule 5 depends on the other files too, so the outcome is worked out on every pass, not cached.
            elsewhereCandidates.append((id, lines, stored, group.path))
          } else {
            cache[AnchorKey(version: group.version, lines: lines, current: current?.id)] = result.anchor
          }
        }
      }
      // Rule 5: outdated new-side comments whose block may have moved to another changed file. It reads every
      // changed file, so it reads them off the main actor and never through the diff, whose view would draw
      // each one (issue #62).
      if !elsewhereCandidates.isEmpty {
        let sources = Self.changedNewSides(in: diff.document)
        let reader = diff.textReader(files: sources.map(\.fileIndex))
        let blocks = elsewhereCandidates.map { Reanchoring.squeezedHashes(of: $0.2, lines: $0.1) }
        let started = ContinuousClock.now
        let found = await Self.otherFiles(sources, reader: reader, blocks: blocks, known: lineHashes, budget: budget)
        lineHashes = Self.keptLineHashes(found.made, known: lineHashes, sources: sources)
        // Only hashes kept for the next pass count: past the limit, the same files are hashed every pass.
        if found.made.keys.contains(where: { lineHashes[$0] != nil }) { madeProgress = true }
        logger.info(
          "Rule 5 searched \(sources.count) files for \(blocks.count) blocks: \(found.made.count) hashed, \(found.files.count) read in full, \(found.complete ? "complete" : "stopped", privacy: .public), \((ContinuousClock.now - started).description, privacy: .public)")
        for (id, lines, stored, path) in elsewhereCandidates {
          // Rule 5 needs every file: a block found in some of them could still be in another.
          guard found.complete, !budget.isSpent() else {
            unplaced.insert(id)
            continue
          }
          if let moved = await Self.movedElsewhere(lines, in: stored, files: found.files, path: path) { anchors[id] = moved }
        }
      }
      if !unplaced.isEmpty {
        logger.info("Re-anchoring ran out of time with \(unplaced.count) comments not placed")
      }
      var composerResults: [UUID: LineAnchor] = [:]
      for (id, path, side, lines) in lineComposers {
        guard let original = await composerContents[id]?.value else { continue }
        let current = await currentContent(path: path, side: side, in: diff)
        var result = await Self.anchor([(CommentID(0), lines)], in: original, to: current)[CommentID(0)]?.anchor
        if let renamed = renamedPath(of: path, side: side, in: diff), result?.lines != nil { result?.path = renamed }
        composerResults[id] = result
      }
      storedVersions = versions
      if cache.keys.contains(where: { anchorCache[$0] == nil }) { madeProgress = true }
      anchorCache = cache
      for thread in threads where thread.comment.scope == .line {
        if unplaced.contains(thread.id) {
          thread.isPlacementPending = true
        } else {
          thread.anchor = anchors[thread.id] ?? thread.anchor
          thread.isPlacementPending = false
        }
      }
      composerAnchors = composerResults
      for composer in composers { composer.anchorStatus = composerResults[composer.id]?.status }
      updateAttachments()
      anchoring = nil
      // A pass that ran out of time tries again at once if it got somewhere, since the next starts where this
      // one stopped. One that got nowhere waits for a change, so a diff too large for the budget cannot loop.
      if needsAnotherPass || (!unplaced.isEmpty && madeProgress) { reanchor() }
    }
  }

  private struct AnchorGroupKey: Hashable {
    var version: ObjectID
    var path: String
    var side: CommentSide
  }

  /// One side of a file in the document on screen, following a rename, or nil if the file is not in it.
  private func currentContent(path: String, side: CommentSide, in diff: DiffViewModel) async -> FileContent? {
    guard let file = diff.document.fileIndex(following: path, side: side.diffSide) else { return nil }
    return await diff.content(file: file, side: side.diffSide)
  }

  /// The path a comment's file has now, if a rename moved it.
  private func renamedPath(of path: String, side: CommentSide, in diff: DiffViewModel) -> String? {
    guard let file = diff.document.fileIndex(following: path, side: side.diffSide) else { return nil }
    let now = diff.document.files[file].path
    return now == path ? nil : now
  }

  @concurrent
  private static func readVersion(
    _ version: ObjectID, of review: Review, connection: ReviewStoreConnection
  ) async -> FileContent? {
    guard let store = try? await connection.store(),
      let bytes = try? store.objects.readBlob(version, from: store.objects.directory(for: review))
    else { return nil }
    return FileContent(id: version, decoding: bytes)
  }

  /// Places comments written against one version with one line map, within their own file. An outdated one
  /// whose block carries enough to be followed elsewhere says so, for rule 5.
  @concurrent
  private static func anchor(
    _ comments: [(CommentID, ClosedRange<Int>)], in original: FileContent, to current: FileContent?
  ) async -> [CommentID: (anchor: LineAnchor, mightHaveMoved: Bool)] {
    let context = Reanchoring.Context(original: original, current: current)
    var anchors: [CommentID: (LineAnchor, Bool)] = [:]
    for (id, lines) in comments {
      let anchor = context.anchor(lines: lines)
      anchors[id] = (anchor, anchor.status == .outdated && context.mightHaveMovedElsewhere(lines: lines))
    }
    return anchors
  }

  /// Rule 5 for one comment: its block in another changed file.
  @concurrent
  private static func movedElsewhere(
    _ lines: ClosedRange<Int>, in original: FileContent, files: [Reanchoring.OtherFile], path: String
  ) async -> LineAnchor? {
    let anchor = Reanchoring.Context(original: original, current: nil).anchor(lines: lines, elsewhere: files, path: path)
    return anchor.status == .moved ? anchor : nil
  }

  /// A changed file for rule 5 to read: its new side's path and blob, and where it is in the document.
  nonisolated struct OtherFileSource: Sendable {
    var path: String
    var blob: ObjectID
    var file: DiffFile
    var fileIndex: Int
  }

  /// Every changed text file in the document whose new side rule 5 searches.
  static func changedNewSides(in document: DiffDocument) -> [OtherFileSource] {
    document.files.enumerated().compactMap { index, file in
      guard case .text = file.content, let new = file.new, let blob = new.blob, blob != file.old?.blob else { return nil }
      return OtherFileSource(path: new.path, blob: blob, file: file, fileIndex: index)
    }
  }

  /// How many files rule 5 reads at once. Each read can start a git process.
  nonisolated static let concurrentReads = 8

  /// The changed files that might hold one of `blocks`, read in full for rule 5, off the main actor.
  ///
  /// Every file's squeezed lines are hashed, or taken from `known`, and only a file that has every line of a
  /// block is read with its base and squeezed, so a pass keeps a few bytes a line rather than every file's
  /// text (issue #62). It stops when the task is cancelled or the budget runs out, and then says it is not
  /// complete. The hashes it made are returned for the next pass, even then.
  @concurrent
  static func otherFiles(
    _ sources: [OtherFileSource], reader: DiffTextReader, blocks: [[UInt64]],
    known: [ObjectID: Reanchoring.LineHashes], budget: TimeBudget
  ) async -> (files: [Reanchoring.OtherFile], made: [ObjectID: Reanchoring.LineHashes], complete: Bool) {
    var made: [ObjectID: Reanchoring.LineHashes] = [:]
    /// Files that might hold a block, with their new side's text if it was read for the hashes.
    var matched: [(source: OtherFileSource, current: FileContent?)] = []
    var complete = true
    func take(_ source: OtherFileSource, _ hashes: Reanchoring.LineHashes, _ current: FileContent?) {
      if blocks.contains(where: hashes.mightContain) { matched.append((source, current)) }
    }
    await withTaskGroup(of: (OtherFileSource, FileContent?).self) { group in
      var reading = 0
      for source in sources {
        guard !Task.isCancelled, !budget.isSpent() else {
          complete = false
          group.cancelAll()
          break
        }
        if let hashes = known[source.blob] ?? made[source.blob] {
          take(source, hashes, nil)
          continue
        }
        if reading == concurrentReads, let (done, current) = await group.next() {
          reading -= 1
          if let current {
            let hashes = Reanchoring.LineHashes(current)
            made[done.blob] = hashes
            take(done, hashes, current)
          }
        }
        group.addTask { (source, await reader.content(of: source.file, side: .new)) }
        reading += 1
      }
      for await (done, current) in group {
        guard let current else { continue }
        let hashes = Reanchoring.LineHashes(current)
        made[done.blob] = hashes
        take(done, hashes, current)
      }
    }
    var files: [Reanchoring.OtherFile] = []
    for (source, text) in matched {
      guard !Task.isCancelled, !budget.isSpent() else { return (files, made, false) }
      var current = text
      if current == nil { current = await reader.content(of: source.file, side: .new) }
      guard let current else { continue }
      let base = source.file.old == nil ? nil : await reader.content(of: source.file, side: .old)
      files.append(Reanchoring.OtherFile(path: source.path, current: current, base: base))
    }
    return (files, made, complete)
  }

  /// The hashes to keep for the next pass: those of the diff on screen, up to ``lineHashesLimit``.
  static func keptLineHashes(
    _ made: [ObjectID: Reanchoring.LineHashes], known: [ObjectID: Reanchoring.LineHashes], sources: [OtherFileSource]
  ) -> [ObjectID: Reanchoring.LineHashes] {
    var kept: [ObjectID: Reanchoring.LineHashes] = [:]
    var bytes = 0
    for source in sources where kept[source.blob] == nil {
      guard let hashes = known[source.blob] ?? made[source.blob] else { continue }
      bytes += hashes.memoryBytes
      guard bytes <= lineHashesLimit else { break }
      kept[source.blob] = hashes
    }
    return kept
  }

  nonisolated static func message(_ error: any Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
  }
}

// MARK: - Views

extension WindowReviewModel: InlineAttachmentProvider {
  func makeView(for attachment: InlineAttachment, width: CGFloat) -> any InlineAttachmentView {
    let view: HostedAttachmentView
    if let thread = threads.first(where: { Self.attachmentID($0) == attachment.id }) {
      view = HostedAttachmentView(width: width, content: ThreadView(model: thread).followsDiffTextSize())
      view.accessibilityLabelProvider = { [weak thread] in
        guard let thread else { return "Comment thread" }
        let status = thread.anchor.map { $0.status == .current ? "" : ", \($0.status.rawValue)" } ?? ""
        return "Comment thread \(thread.id), \(thread.anchorDescription)\(status)"
      }
    } else if let composer = composers.first(where: { Self.attachmentID($0) == attachment.id }) {
      view = HostedAttachmentView(width: width, content: ComposerView(model: composer).followsDiffTextSize())
      view.accessibilityLabelProvider = { [weak composer] in composer?.title ?? "New comment" }
    } else {
      view = HostedAttachmentView(width: width, content: EmptyView())
    }
    return view
  }
}

// MARK: - Actions

extension WindowReviewModel: ReviewActions {
  func submit(_ composer: ComposerModel) async throws {
    guard let diff else { return }
    if composer === note {
      try await submitNote(base: diff.document.comparison.base.id)
      return
    }
    let store = try await connection.store()
    let anchor: CommentAnchor
    switch composer.target {
    case .review:
      anchor = .review
    case let .file(path):
      anchor = .file(path: path)
    case let .lines(path, side, lines):
      // The lines are numbers in the text the composer opened on, so that text is what the comment keeps.
      guard let content = await composerContents[composer.id]?.value else {
        throw CommentError.contentUnavailable(path)
      }
      anchor = .lines(path: path, side: side, lines: lines, content: content)
    }
    let review = try await openReview(in: store, base: diff.document.comparison.base.id)
    let comment = try await store.addComment(anchor, body: composer.text, to: review)
    composerContents[composer.id] = nil
    unsavedText[composer.target] = nil
    // The observation may already have delivered the new thread.
    if threadsByID[comment.id] != nil {
      composers.removeAll { $0.id == composer.id }
      updateAttachments()
    } else {
      savedComposers[comment.id] = composer.id
    }
    focusDiffs()
  }

  /// Saves the note as a review comment. Its text leaves the field at once, so the next note can be typed while this
  /// one is saved, and comes back if it cannot be saved. The field keeps the keys.
  private func submitNote(base: ObjectID) async throws {
    let body = note.text
    note.replaceText("")
    do {
      let store = try await connection.store()
      _ = try await store.addComment(.review, body: body, to: openReview(in: store, base: base))
    } catch {
      note.replaceText(note.text.isEmpty ? body : body + "\n" + note.text)
      throw error
    }
  }

  /// The comparison's review, started if this is its first comment.
  private func openReview(in store: ReviewStore, base: ObjectID) async throws -> Review {
    if let review { return review }
    return try await store.startReview(for: key, base: base, launchedBy: launchSession)
  }

  /// Closes a composer. With `keepingText`, as after Escape, its text comes back when the same comment is
  /// started again.
  func close(_ composer: ComposerModel, keepingText: Bool) {
    // The note field is always there, so Escape only leaves it.
    if composer === note {
      if let focusDiffOnScreen { focusDiffOnScreen() } else { focusDiffs() }
      return
    }
    composers.removeAll { $0.id == composer.id }
    composerContents[composer.id] = nil
    let text = composer.text
    let keeps = keepingText && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    unsavedText[composer.target] = keeps ? text : nil
    composerAnchors[composer.id] = nil
    updateAttachments()
    focusDiffs()
  }

  func reply(to comment: CommentID, body: String) async throws {
    let store = try await connection.store()
    _ = try await store.reply(to: comment, body: body, by: .user)
  }

  func setStatus(_ status: CommentStatus, of comment: CommentID) async throws {
    let store = try await connection.store()
    _ = try await store.setStatus(status, of: [comment], by: .user)
  }

  func edit(_ comment: CommentID, body: String) async throws {
    let store = try await connection.store()
    try await store.editComment(comment, body: body)
  }

  func delete(_ comment: CommentID) async throws {
    let store = try await connection.store()
    try await store.deleteComment(comment)
    focusDiffs()
  }

  func returnFocusToDiff() {
    focusDiffs()
  }
}

enum CommentError: Error, LocalizedError {
  case contentUnavailable(String)

  var errorDescription: String? {
    switch self {
    case let .contentUnavailable(path): "The text of \(path) is not available, so the comment cannot keep it."
    }
  }
}

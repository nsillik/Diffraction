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
  /// Why comments are unavailable, if the store could not be opened or read.
  private(set) var problem: String?

  @ObservationIgnored private weak var diff: DiffViewModel?
  @ObservationIgnored private var threadsByID: [CommentID: ThreadModel] = [:]
  /// Composers whose comment is saved, waiting for its thread to arrive before they close.
  @ObservationIgnored private var savedComposers: [CommentID: UUID] = [:]
  /// The text each line comment's composer was opened on. The comment keeps that version, so its lines
  /// mean what the reader saw even if the agent edits the file while they type.
  @ObservationIgnored private var composerContents: [UUID: Task<FileContent?, Never>] = [:]
  /// What was typed into composers that were closed without saving, by target, so reopening restores it.
  @ObservationIgnored private var unsavedText: [ComposerModel.Target: String] = [:]
  @ObservationIgnored @Dependency(\.reviewStore) private var connection

  init(key: ReviewKey) {
    self.key = key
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
    review = snapshot.review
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
    // A saved comment's composer closes once its thread is there to take its place.
    for (comment, composer) in savedComposers where byID[comment] != nil {
      savedComposers[comment] = nil
      composers.removeAll { $0.id == composer }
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

  /// Opens a composer for a request from the diff, or focuses one already open for the same target.
  func commentRequested(_ request: CommentRequest) {
    let target: ComposerModel.Target =
      switch request.target {
      case .review: .review
      case let .file(path): .file(path: path)
      case let .lines(path, side, lines): .lines(path: path, side: CommentSide(side), lines: lines)
      }
    if let existing = composers.first(where: { $0.target == target }) {
      diff?.revealAttachment(Self.attachmentID(existing))
      return
    }
    let composer = ComposerModel(target: target, actions: self)
    composer.text = unsavedText[target] ?? ""
    composers.append(composer)
    if case let .lines(path, side, _) = target, let diff {
      composerContents[composer.id] = Self.captureContent(path: path, side: side.diffSide, in: diff)
    }
    updateAttachments()
    diff?.revealAttachment(Self.attachmentID(composer))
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

  /// Starts a comment on the whole review.
  func commentOnReview() {
    commentRequested(CommentRequest(target: .review, fileIndex: nil))
  }

  // MARK: Attachments

  static func attachmentID(_ thread: ThreadModel) -> String { "thread-\(thread.id.rawValue)" }
  static func attachmentID(_ composer: ComposerModel) -> String { "composer-\(composer.id.uuidString)" }

  private func updateAttachments() {
    guard let diff else { return }
    var attachments: [InlineAttachment] = []
    for thread in threads {
      guard let placement = placement(of: thread.comment) else { continue }
      attachments.append(InlineAttachment(id: Self.attachmentID(thread), placement: placement))
    }
    for composer in composers {
      attachments.append(InlineAttachment(id: Self.attachmentID(composer), placement: placement(of: composer.target)))
    }
    diff.setAttachments(attachments)
  }

  /// Where a thread sits: below its last line, below its file's header, or above the first file.
  ///
  /// Milestone 2 places a comment at the line numbers it was written on. Following lines through live
  /// refresh arrives with the inspector.
  private func placement(of comment: Comment) -> InlineAttachment.Placement? {
    switch comment.scope {
    case .review: return .top
    case .file: return comment.path.map { .file(path: $0) }
    case .line:
      guard let path = comment.path, let side = comment.side, let lines = comment.lines else { return nil }
      return .line(path: path, side: side.diffSide, line: lines.upperBound)
    }
  }

  private func placement(of target: ComposerModel.Target) -> InlineAttachment.Placement {
    switch target {
    case .review: .top
    case let .file(path): .file(path: path)
    case let .lines(path, side, lines): .line(path: path, side: side.diffSide, line: lines.upperBound)
    }
  }

  static func message(_ error: any Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
  }
}

// MARK: - Views

extension WindowReviewModel: InlineAttachmentProvider {
  func makeView(for attachment: InlineAttachment, width: CGFloat) -> any InlineAttachmentView {
    let view: HostedAttachmentView
    if let thread = threads.first(where: { Self.attachmentID($0) == attachment.id }) {
      view = HostedAttachmentView(width: width, content: ThreadView(model: thread))
      view.setAccessibilityLabel("Comment thread \(thread.id), \(thread.anchorDescription)")
    } else if let composer = composers.first(where: { Self.attachmentID($0) == attachment.id }) {
      view = HostedAttachmentView(width: width, content: ComposerView(model: composer))
      view.setAccessibilityLabel(composer.title)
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
    let review: Review
    if let existing = self.review {
      review = existing
    } else {
      review = try await store.startReview(for: key, base: diff.document.comparison.base.id)
    }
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
    diff.focusDiff()
  }

  /// Closes a composer. With `keepingText`, as after Escape, its text comes back when the same comment is
  /// started again.
  func close(_ composer: ComposerModel, keepingText: Bool) {
    composers.removeAll { $0.id == composer.id }
    composerContents[composer.id] = nil
    let text = composer.text
    let keeps = keepingText && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    unsavedText[composer.target] = keeps ? text : nil
    updateAttachments()
    diff?.focusDiff()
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
    diff?.focusDiff()
  }

  func returnFocusToDiff() {
    diff?.focusDiff()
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

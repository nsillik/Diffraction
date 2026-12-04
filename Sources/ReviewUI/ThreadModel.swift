import Foundation
import Observation
import ReviewStore

/// What a thread or composer can ask the window to do. The window's review model provides it.
@MainActor
public protocol ReviewActions: AnyObject {
  func reply(to comment: CommentID, body: String) async throws
  func setStatus(_ status: CommentStatus, of comment: CommentID) async throws
  func edit(_ comment: CommentID, body: String) async throws
  func delete(_ comment: CommentID) async throws
  /// Saves a new comment from a composer.
  func submit(_ composer: ComposerModel) async throws
  /// Closes a composer without saving. Kept text comes back when the same comment is started again.
  func close(_ composer: ComposerModel, keepingText: Bool)
  /// Gives the keys back to the diff.
  func returnFocusToDiff()
}

/// One thread as the inline view and the inspector show it, with what the reader is typing into it.
///
/// The window keeps one model per thread and updates it in place as the database changes, so a reply
/// being typed survives an agent's reply arriving.
@MainActor
@Observable
public final class ThreadModel: Identifiable {
  public let id: CommentID
  public private(set) var thread: ReviewThread
  public var replyDraft = ""
  public var isCollapsed: Bool
  public var isEditing = false
  public var editDraft = ""
  /// Increase to put the keys in the edit's field and the reply's field. Both can show at once.
  public private(set) var editFocusRequest = 0
  public private(set) var replyFocusRequest = 0
  public private(set) var isWorking = false
  public var errorMessage: String?
  /// Where a line or file comment sits in the code on screen. Nil until it is worked out, and for a review
  /// comment. A file comment's has no lines.
  public var anchor: LineAnchor?
  @ObservationIgnored public weak var actions: (any ReviewActions)?

  public init(thread: ReviewThread, actions: (any ReviewActions)?) {
    self.id = thread.comment.id
    self.thread = thread
    self.isCollapsed = thread.comment.status == .resolved
    self.actions = actions
  }

  public var comment: Comment { thread.comment }

  /// Takes a newer copy of the thread. A thread that becomes resolved collapses, and one that is reopened
  /// expands; what the reader is typing is kept.
  public func update(_ thread: ReviewThread) {
    guard thread != self.thread else { return }
    let wasResolved = self.thread.comment.status == .resolved
    let isResolved = thread.comment.status == .resolved
    self.thread = thread
    if isResolved != wasResolved { isCollapsed = isResolved }
  }

  /// Whether the comment has lost its lines, or its file. It then shows only in the inspector.
  public var isOutdated: Bool { anchor?.status == .outdated }

  /// Whether re-anchoring ran out of time before placing the comment in the diff on screen. It then shows only
  /// in the inspector, and the next refresh tries again (issue #62).
  public var isPlacementPending = false

  /// Whether the thread has no place in the diff, so it opens in the inspector instead.
  public var opensInInspector: Bool { isOutdated || isPlacementPending }

  /// Where the comment points now, such as "Sources/Cart.swift, lines 3–5, new". An outdated comment
  /// gives the lines it was written on.
  public var anchorDescription: String {
    switch comment.scope {
    case .review: return "Review"
    case .file: return anchor?.path ?? comment.path ?? ""
    case .line:
      // A comment whose code moved to another file names that file.
      let path = anchor?.path ?? comment.path ?? ""
      guard let lines = anchor?.lines ?? comment.lines else { return path }
      let span = lines.count == 1 ? "line \(lines.lowerBound)" : "lines \(lines.lowerBound)\u{2013}\(lines.upperBound)"
      return "\(path), \(span), \(comment.side == .old ? "old" : "new")"
    }
  }

  public var canReply: Bool { !comment.isDraft && comment.status != .resolved }

  /// Whether there is typed text that is not saved: a reply, or an edit that differs from the comment (issue #61).
  public var hasUnsavedReply: Bool { !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  public var hasUnsavedEdit: Bool { isEditing && editDraft != comment.body }

  /// A thread's field that can hold unsaved text.
  public enum Field {
    case edit
    case reply
  }

  /// Expands the thread and puts the keys in one of its fields.
  public func requestFocus(_ field: Field) {
    isCollapsed = false
    switch field {
    case .edit: editFocusRequest += 1
    case .reply: replyFocusRequest += 1
    }
  }

  // MARK: Actions

  public func replyTapped() async {
    let body = replyDraft
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    await perform { try await $0.reply(to: self.id, body: body) } then: { self.replyDraft = "" }
  }

  /// Discards the reply being written, as the Cancel button does.
  public func cancelReplyTapped() {
    replyDraft = ""
    actions?.returnFocusToDiff()
  }

  /// Leaves the reply field, as Escape does. What was typed stays, so a stray Escape loses nothing.
  public func leaveReplyTapped() {
    actions?.returnFocusToDiff()
  }

  public func resolveTapped() async {
    await perform { try await $0.setStatus(.resolved, of: self.id) }
  }

  public func reopenTapped() async {
    await perform { try await $0.setStatus(.open, of: self.id) }
  }

  public func editTapped() {
    editDraft = comment.body
    isEditing = true
  }

  public func cancelEditTapped() {
    isEditing = false
    editDraft = ""
  }

  public func saveEditTapped() async {
    let body = editDraft
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    await perform { try await $0.edit(self.id, body: body) } then: {
      self.isEditing = false
      self.editDraft = ""
    }
  }

  public func deleteTapped() async {
    await perform { try await $0.delete(self.id) }
  }

  public func toggleCollapsed() {
    isCollapsed.toggle()
  }

  private func perform(
    _ action: (any ReviewActions) async throws -> Void, then success: () -> Void = {}
  ) async {
    guard let actions, !isWorking else { return }
    isWorking = true
    defer { isWorking = false }
    do {
      try await action(actions)
      errorMessage = nil
      success()
    } catch {
      errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }
}

/// A new comment being written, before it is saved.
@MainActor
@Observable
public final class ComposerModel: Identifiable {
  public enum Target: Hashable, Sendable {
    case review
    case file(path: String)
    case lines(path: String, side: CommentSide, lines: ClosedRange<Int>)
  }

  public let id: UUID
  public let target: Target
  /// How the composer's lines relate to the code now, after a refresh. Nil until there is one.
  public var anchorStatus: AnchorStatus?
  public var text = ""
  /// Increases to put the keys back in the composer's field.
  public private(set) var focusRequest = 0
  public private(set) var isSaving = false
  public var errorMessage: String?
  /// The last ``focusRequest`` the note field answered, kept here because the inspector can close and reopen.
  @ObservationIgnored var answeredFocusRequest = 0
  /// Shows replaced text in the note field at once, and gives up its keys. The field provides them.
  @ObservationIgnored var fieldTextReplaced: ((String) -> Void)?
  @ObservationIgnored var fieldLeft: (() -> Void)?
  @ObservationIgnored public weak var actions: (any ReviewActions)?

  public init(id: UUID = UUID(), target: Target, actions: (any ReviewActions)?) {
    self.id = id
    self.target = target
    self.actions = actions
  }

  public var title: String {
    switch target {
    case .review: "Comment on the review"
    case let .file(path): "Comment on \(path)"
    case let .lines(path, side, lines):
      lines.count == 1
        ? "Comment on \(path), line \(lines.lowerBound), \(side == .old ? "old" : "new")"
        : "Comment on \(path), lines \(lines.lowerBound)\u{2013}\(lines.upperBound), \(side == .old ? "old" : "new")"
    }
  }

  public var canSubmit: Bool { !isSaving && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  /// Whether the composer holds text that is not saved (issue #61).
  public var hasUnsavedText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  /// Puts the keys in the composer's field.
  public func requestFocus() {
    focusRequest += 1
  }

  /// Replaces the text from outside the note field. The field shows it at once, not at SwiftUI's next update, so a
  /// key typed in between never brings the old text back.
  public func replaceText(_ text: String) {
    self.text = text
    fieldTextReplaced?(text)
  }

  /// Gives the note field's keys back, if it has them, such as when the inspector closes.
  public func leaveField() {
    fieldLeft?()
  }

  public func submitTapped() async {
    guard canSubmit, let actions else { return }
    isSaving = true
    defer { isSaving = false }
    do {
      try await actions.submit(self)
      errorMessage = nil
    } catch {
      errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  /// Discards the comment, as the Cancel button does.
  public func cancelTapped() {
    actions?.close(self, keepingText: false)
  }

  /// Closes the composer, as Escape does. Starting the same comment again brings the text back.
  public func escapePressed() {
    actions?.close(self, keepingText: true)
  }
}

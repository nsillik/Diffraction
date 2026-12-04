import Foundation
import Git

/// Attachments and comment requests (see docs/ux.md, "Adding a comment").
extension DiffViewModel {
  /// Shows these attachments among the rows. Views of attachments that remain are kept, so their focus and
  /// text survive.
  ///
  /// With `keepingPlace`, the rows on screen stay where they are when views above the first file come or go.
  public func setAttachments(_ attachments: [InlineAttachment], keepingPlace: Bool = false) {
    guard attachments != self.attachments else { return }
    self.attachments = attachments
    attachmentsKeepPlace = keepingPlace
    view?.modelDidChangeAttachments()
  }

  /// Scrolls as little as possible to show an attachment.
  public func revealAttachment(_ id: String) {
    view?.modelRequestsReveal(.attachment(id))
  }

  /// Gives the keys back to the diff, such as after a comment is saved or cancelled.
  public func focusDiff() {
    view?.modelRequestsFocus()
  }

  /// One side of a file's text as the diff shows it now, if it has loaded. A previous version shown while
  /// it loads does not count.
  public func loadedContent(file: Int, side: DiffSide) -> FileContent? {
    guard document.files.indices.contains(file) else { return nil }
    return text(file: file, side: side).content
  }

  /// One side of a file's text, loading it first if needed. Nil if it cannot be loaded.
  public func content(file: Int, side: DiffSide) async -> FileContent? {
    guard document.files.indices.contains(file) else { return nil }
    if let content = text(file: file, side: side).content { return content }
    await ensureText(files: [file], side: side)
    return text(file: file, side: side).content
  }

  // MARK: Requests

  /// What a comment on some lines comes to under the diff's ``CommentPolicy``.
  public enum LineCommentTarget: Equatable {
    case request(CommentRequest)
    /// The lines cannot take a comment, for this reason.
    case unavailable(String)
  }

  /// What `c` would comment on: the selected lines, or the cursor's line, or why they cannot take a comment.
  /// Nil when the cursor is on no line.
  ///
  /// A selection stays on one side. One that crosses into another file is cut at the end of the file its
  /// head is in.
  public var commentTargetAtCursor: LineCommentTarget? {
    let rows = document.rows
    if let selection, !selection.isEmpty {
      let file = rows[min(selection.head.row, rows.count - 1)].fileIndex
      let selected = selection.rows.filter { $0 < rows.count && rows[$0].fileIndex == file }
      if selected.contains(where: { rows[$0].cell(on: selection.side) != nil }) {
        return lineTarget(file: file, side: selection.side, rows: selected)
      }
    }
    guard let cursor, cursor.row < rows.count, rows[cursor.row].cell(on: cursor.side) != nil else { return nil }
    return lineTarget(file: rows[cursor.row].fileIndex, side: cursor.side, rows: [cursor.row])
  }

  /// What `c` comments on, when the lines can take a comment.
  public var commentRequestAtCursor: CommentRequest? {
    guard case let .request(request) = commentTargetAtCursor else { return nil }
    return request
  }

  /// Asks to comment on the selected lines or the cursor's line, as `c` does. Lines that cannot take a
  /// comment are explained at the line instead. Returns false if there is no line to comment on.
  @discardableResult
  public func commentAtCursor() -> Bool {
    guard let target = commentTargetAtCursor, let cursor else { return false }
    isExtendingLines = false
    switch target {
    case let .request(request): commentRequested?(request)
    case let .unavailable(reason): view?.modelExplainsNoComment(reason, row: cursor.row, side: cursor.side)
    }
    return true
  }

  /// Asks to comment on the whole review, as `C` does. A diff that takes no comments says why at the cursor.
  /// Returns false if nothing could be done.
  func commentOnReview() -> Bool {
    if case let .nothing(reason) = commentPolicy {
      guard let cursor else { return false }
      view?.modelExplainsNoComment(reason, row: cursor.row, side: cursor.side)
      return true
    }
    guard let commentRequested else { return false }
    commentRequested(CommentRequest(target: .review, fileIndex: nil))
    return true
  }

  /// Asks to comment on one line, as a click on its number or the gutter's `+` does. The cursor moves to it.
  func commentOnLine(row: Int, side: DiffSide) {
    guard document.rows.indices.contains(row), document.rows[row].cell(on: side) != nil else { return }
    click(row: row, side: side)
    switch lineTarget(file: document.rows[row].fileIndex, side: side, rows: [row]) {
    case let .request(request): commentRequested?(request)
    case let .unavailable(reason): view?.modelExplainsNoComment(reason, row: row, side: side)
    }
  }

  /// Why a line cannot take a comment, for the gutter's hover, or nil if it can.
  func commentRestriction(row: Int, side: DiffSide) -> String? {
    guard document.rows.indices.contains(row), document.rows[row].cell(on: side) != nil else { return nil }
    guard case let .unavailable(reason) = lineTarget(file: document.rows[row].fileIndex, side: side, rows: [row])
    else { return nil }
    return reason
  }

  /// Asks to comment on a whole file, as a file header's comment button does. A file that cannot take a
  /// comment says why at its header.
  public func commentOnFile(_ fileIndex: Int) {
    guard allowsComments, document.files.indices.contains(fileIndex) else { return }
    if let reason = fileCommentRestriction(fileIndex) {
      view?.modelExplainsNoComment(reason, row: document.files[fileIndex].rows.lowerBound, side: .new)
      return
    }
    commentRequested?(CommentRequest(target: .file(path: document.files[fileIndex].path), fileIndex: fileIndex))
  }

  /// Why a file cannot take comments, on its lines or as a whole, or nil if it can.
  public func fileCommentRestriction(_ fileIndex: Int) -> String? {
    switch commentPolicy {
    case .everything: return nil
    case let .nothing(reason): return reason
    case let .newSide(_, unavailable):
      guard document.files.indices.contains(fileIndex) else { return nil }
      return unavailable[document.files[fileIndex].path]
    }
  }

  /// The file the reader is in, for a file comment from the menu.
  public var fileAtCursor: Int? {
    if let cursor, cursor.row < document.rows.count { return document.rows[cursor.row].fileIndex }
    return currentFileIndex
  }

  /// A comment on rows of one file and side, under the policy. On the new side only, the old side of
  /// unchanged lines comments on their new side; a removed line among them makes the comment unavailable.
  private func lineTarget(file: Int, side: DiffSide, rows: [Int]) -> LineCommentTarget {
    let all = document.rows
    // Rows where the side is filler are not part of the comment.
    let rows = rows.filter { all[$0].cell(on: side) != nil }
    var commentSide = side
    switch commentPolicy {
    case .everything:
      break
    case let .nothing(reason):
      return .unavailable(reason)
    case let .newSide(reason, unavailable):
      if let fileReason = unavailable[document.files[file].path] { return .unavailable(fileReason) }
      if side == .old {
        guard rows.allSatisfy({ all[$0].kind == .context }) else { return .unavailable(reason) }
        commentSide = .new
      }
    }
    let lines = rows.compactMap { all[$0].cell(on: commentSide)?.line }
    guard let first = lines.min(), let last = lines.max() else { return .unavailable("These lines cannot take a comment.") }
    return .request(
      CommentRequest(target: .lines(path: document.files[file].path, side: commentSide, lines: first...last), fileIndex: file))
  }
}

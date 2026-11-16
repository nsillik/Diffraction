import Foundation
import Git

/// Attachments and comment requests (see docs/ux.md, "Adding a comment").
extension DiffViewModel {
  /// Shows these attachments among the rows. Views of attachments that remain are kept, so their focus and
  /// text survive.
  public func setAttachments(_ attachments: [InlineAttachment]) {
    guard attachments != self.attachments else { return }
    self.attachments = attachments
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

  /// What `c` comments on: the selected lines, or the cursor's line. Nil when the cursor is on no line.
  ///
  /// A selection stays on one side. One that crosses into another file is cut at the end of the file its
  /// head is in.
  public var commentRequestAtCursor: CommentRequest? {
    let rows = document.rows
    if let selection, !selection.isEmpty {
      let file = rows[min(selection.head.row, rows.count - 1)].fileIndex
      let lines = selection.rows.compactMap { index -> Int? in
        guard index < rows.count, rows[index].fileIndex == file else { return nil }
        return rows[index].cell(on: selection.side)?.line
      }
      if let first = lines.min(), let last = lines.max() {
        return lineRequest(file: file, side: selection.side, lines: first...last)
      }
    }
    guard let cursor, cursor.row < rows.count, let line = rows[cursor.row].cell(on: cursor.side)?.line else { return nil }
    return lineRequest(file: rows[cursor.row].fileIndex, side: cursor.side, lines: line...line)
  }

  /// Asks to comment on the selected lines or the cursor's line, as `c` does. Returns false if there is
  /// no line to comment on.
  @discardableResult
  public func commentAtCursor() -> Bool {
    guard let request = commentRequestAtCursor else { return false }
    isExtendingLines = false
    commentRequested?(request)
    return true
  }

  /// Asks to comment on one line, as a click on its number or the gutter's `+` does. The cursor moves to it.
  func commentOnLine(row: Int, side: DiffSide) {
    guard document.rows.indices.contains(row), let line = document.rows[row].cell(on: side)?.line else { return }
    click(row: row, side: side)
    commentRequested?(lineRequest(file: document.rows[row].fileIndex, side: side, lines: line...line))
  }

  /// Asks to comment on a whole file, as a file header's comment button does.
  public func commentOnFile(_ fileIndex: Int) {
    guard document.files.indices.contains(fileIndex) else { return }
    commentRequested?(CommentRequest(target: .file(path: document.files[fileIndex].path), fileIndex: fileIndex))
  }

  /// The file the reader is in, for a file comment from the menu.
  public var fileAtCursor: Int? {
    if let cursor, cursor.row < document.rows.count { return document.rows[cursor.row].fileIndex }
    return currentFileIndex
  }

  private func lineRequest(file: Int, side: DiffSide, lines: ClosedRange<Int>) -> CommentRequest {
    CommentRequest(target: .lines(path: document.files[file].path, side: side, lines: lines), fileIndex: file)
  }
}

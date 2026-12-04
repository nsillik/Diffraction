import AppKit
import Git

/// Attachments among the rows, and the gutter's comment button.
///
/// An attachment sits in extra space below its row: a line attachment under its side's column, and a file
/// or review attachment across the whole width. Several attachments on one row stack in the model's order.
extension DiffDocumentView {
  /// Space above, between, and below attachments on a row.
  static let attachmentGap: CGFloat = 6

  /// Creates views for new attachments and removes views of attachments that are gone.
  func syncAttachmentViews() {
    let ids = Set(model.attachments.map(\.id))
    for (id, view) in attachmentViews where !ids.contains(id) {
      view.removeFromSuperview()
      attachmentViews[id] = nil
    }
    guard let provider = model.attachmentProvider else { return }
    for attachment in model.attachments where attachmentViews[attachment.id] == nil {
      let view = provider.makeView(for: attachment, width: attachmentColumn(attachment.placement).width)
      let id = attachment.id
      view.onHeightChange = { [weak self] _ in self?.attachmentHeightChanged(id) }
      addSubview(view, positioned: .below, relativeTo: gutterButton)
      attachmentViews[id] = view
    }
  }

  /// Finds each attachment's row in the document on screen. Each file side with attachments is scanned
  /// once, so this costs one pass over those files however many threads they have.
  func resolveAttachmentRows() {
    let document = model.document
    var rows: [String: Int] = [:]
    var lineRows: [AttachmentFileSide: [Int: Int]] = [:]
    func row(file: Int, side: DiffSide, line: Int) -> Int? {
      let key = AttachmentFileSide(file: file, side: side)
      if lineRows[key] == nil {
        var map: [Int: Int] = [:]
        for index in document.files[file].rows {
          if let shown = document.rows[index].cell(on: side)?.line { map[shown] = index }
        }
        lineRows[key] = map
      }
      // A line hidden in a collapsed region is found by the slower scan, which knows collapsed rows.
      return lineRows[key]?[line] ?? document.rowIndex(fileIndex: file, side: side, line: line)
    }
    for attachment in model.attachments {
      switch attachment.placement {
      case .top:
        if !document.rows.isEmpty { rows[attachment.id] = RowLayout.aboveFirstRow }
      case let .file(path):
        // Found here, in the document being laid out, so a file that leaves, returns, or is renamed takes its
        // threads with it and the reader keeps their place (issue #77).
        if let file = document.fileIndex(following: path, side: .new)
          ?? attachment.renamedPath.flatMap({ fileIndexByPath[$0] })
        {
          rows[attachment.id] = document.files[file].rows.lowerBound
        }
      case let .line(path, side, line):
        guard let file = fileIndexByPath[path] else { continue }
        // A line the diff does not show at all goes to the end of its file.
        rows[attachment.id] = row(file: file, side: side, line: line) ?? document.files[file].rows.upperBound - 1
      }
    }
    attachmentRows = rows
  }

  /// The extra space each row needs for its attachments.
  func attachmentExtras() -> [Int: CGFloat] {
    var extras: [Int: CGFloat] = [:]
    for attachment in model.attachments {
      guard let row = attachmentRows[attachment.id], let view = attachmentViews[attachment.id] else { continue }
      extras[row, default: Self.attachmentGap] += view.height + Self.attachmentGap
    }
    return extras
  }

  /// Where an attachment sits across the width: under its side's column, or across the whole view.
  func attachmentColumn(_ placement: InlineAttachment.Placement) -> (x: CGFloat, width: CGFloat) {
    let inset: CGFloat = 12
    switch placement {
    case let .line(_, side, _):
      let column = columns.side(side)
      return (column.minX + inset, max(120, column.width - inset * 2))
    case .top, .file:
      return (inset, max(120, bounds.width - inset * 2))
    }
  }

  /// Places every attachment view in its row's extra space.
  func positionAttachments() {
    var offsets: [Int: CGFloat] = [:]
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for attachment in model.attachments {
      guard let view = attachmentViews[attachment.id] else { continue }
      guard let row = attachmentRows[attachment.id] else {
        view.isHidden = true
        continue
      }
      view.isHidden = false
      let column = attachmentColumn(attachment.placement)
      view.setWidth(column.width)
      let offset = offsets[row] ?? Self.attachmentGap
      let origin = NSPoint(x: column.x, y: layout.extraTop(below: row) + offset)
      if view.frame.origin != origin { view.setFrameOrigin(origin) }
      offsets[row] = offset + view.height + Self.attachmentGap
    }
    CATransaction.commit()
  }

  /// An attachment grew or shrank: the rows below it move, and the reader's place is kept if it is above.
  func attachmentHeightChanged(_ id: String) {
    guard let row = attachmentRows[id] else { return }
    let before = layout.height
    let wasAbove = scrollView.map { layout.extraTop(below: row) < $0.visibleTop } ?? false
    let visibleTop = scrollView?.visibleTop ?? 0
    var extra = Self.attachmentGap
    for attachment in model.attachments where attachmentRows[attachment.id] == row {
      extra += (attachmentViews[attachment.id]?.height ?? 0) + Self.attachmentGap
    }
    layout.setExtra(extra, below: row)
    resizeToFit()
    positionAttachments()
    if heldPlace != nil {
      // Threads growing after a font change keep the row being read where it was.
      restoreHeldPlace()
    } else if wasAbove, let scrollView {
      scrollView.scroll(toVisibleTop: visibleTop + layout.height - before, forCommand: true)
    }
    tile()
  }

  /// Every placed attachment's row and view, for accessibility.
  var placedAttachmentViews: [(row: Int, view: NSView)] {
    model.attachments.compactMap { attachment in
      guard let row = attachmentRows[attachment.id], let view = attachmentViews[attachment.id] else { return nil }
      return (row, view)
    }
  }

  func attachmentFrame(_ id: String) -> CGRect? {
    guard attachmentRows[id] != nil, let view = attachmentViews[id] else { return nil }
    return view.frame
  }

  // MARK: Gutter

  /// Whether a point is over a side's line numbers or change marks.
  func isInGutter(_ point: CGPoint, side: DiffSide) -> Bool {
    if columns.unified { return point.x >= 0 && point.x < columns.gutterWidth }
    let column = columns.side(side)
    return point.x >= column.minX && point.x < column.minX + columns.gutterWidth
  }

  /// Shows the `+` in the gutter of the line under the pointer, on the side under it. Nothing depends on
  /// it: a click on the line number and `c` do the same. A line that cannot take a comment shows a dimmed
  /// button instead, whose tooltip says why, and a click on it says so at the line.
  func updateGutterButton() {
    guard let window, window.isKeyWindow else {
      gutterButton.isHidden = true
      return
    }
    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    guard visibleRect.contains(point), let row = layout.row(at: point.y), point.y < layout.bottom(of: row) else {
      gutterButton.isHidden = true
      return
    }
    let documentRow = model.document.rows[row]
    let side = (documentRow.kind == .change ? unifiedSide(of: documentRow) : nil) ?? columns.side(at: point.x)
    guard documentRow.cell(on: side) != nil, scrollView?.readingViewport.contains(point) ?? true
    else {
      gutterButton.isHidden = true
      return
    }
    let column = columns.side(side)
    // On a wrapped line's first visual line, beside its number.
    let lineHeight = min(layout.height(of: row), metrics.lineHeight)
    let size = min(columns.markWidth, lineHeight)
    let frame = CGRect(
      x: column.minX + columns.markX, y: layout.top(of: row) + (lineHeight - size) / 2, width: size, height: size)
    gutterButton.line = (row, side, model.document.generation)
    gutterButton.restriction = model.commentRestriction(row: row, side: side)
    if gutterButton.frame != frame { gutterButton.frame = frame }
    gutterButton.isHidden = false
  }
}

extension DiffDocumentView {
  func modelDidChangeAttachments() {
    let firstTop = layout.isEmpty ? 0 : layout.top(of: 0)
    let visibleTop = scrollView?.visibleTop ?? 0
    syncAttachmentViews()
    resolveAttachmentRows()
    layout.setExtras(attachmentExtras())
    resizeToFit()
    positionAttachments()
    // A review comment goes above the first file, which would push the rows being read down (issue #76).
    let moved = (layout.isEmpty ? 0 : layout.top(of: 0)) - firstTop
    if model.attachmentsKeepPlace, moved != 0, let scrollView {
      if heldPlace != nil { restoreHeldPlace() } else { scrollView.scroll(toVisibleTop: visibleTop + moved, forCommand: true) }
    }
    accessibility.documentDidChange()
    tile()
  }

  func modelRequestsFocus() {
    window?.makeFirstResponder(self)
  }
}

private struct AttachmentFileSide: Hashable {
  var file: Int
  var side: DiffSide
}

/// The `+` that appears in the gutter on hover and starts a comment on that line.
final class GutterCommentButton: NSButton {
  /// The line it comments on, in the document of that generation.
  var line: (row: Int, side: DiffSide, generation: Int)?
  /// Why the line cannot take a comment, if it cannot. The button is then dimmed, and its tooltip says why.
  var restriction: String? {
    didSet {
      guard restriction != oldValue else { return }
      if let restriction {
        image = NSImage(systemSymbolName: "nosign", accessibilityDescription: restriction)
        contentTintColor = .tertiaryLabelColor
        setAccessibilityLabel(restriction)
        toolTip = restriction
      } else {
        image = NSImage(systemSymbolName: "plus.square.fill", accessibilityDescription: "Comment on this line")
        contentTintColor = .controlAccentColor
        setAccessibilityLabel("Comment on this line")
        toolTip = "Comment on this line"
      }
    }
  }

  init() {
    super.init(frame: .zero)
    isBordered = false
    bezelStyle = .regularSquare
    imagePosition = .imageOnly
    image = NSImage(systemSymbolName: "plus.square.fill", accessibilityDescription: "Comment on this line")
    contentTintColor = .controlAccentColor
    setAccessibilityLabel("Comment on this line")
    toolTip = "Comment on this line"
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

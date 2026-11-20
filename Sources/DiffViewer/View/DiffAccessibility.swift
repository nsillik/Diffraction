import AppKit
import Git

/// The diff's accessibility baseline.
///
/// The view draws its own text, so assistive apps see nothing unless it describes itself. For the rows
/// near the viewport it exposes, in reading order, each file header, and each side of each line as static
/// text such as "New line 12, added: let total = 0". Collapsed rows and notices are one element each. The
/// cursor's element reports itself focused, and moving the cursor posts a focus change, so VoiceOver reads
/// each line as `j` and `k` move through the diff.
///
/// This is not yet the per-side `NSAccessibilityNavigableStaticText` the diff-view spike recommends.
/// VoiceOver cannot read past the rows near the viewport, or move by word or character within a line.
final class DiffAccessibility {
  weak var view: DiffDocumentView?
  private var elements: [Key: DiffCellElement] = [:]

  struct Key: Hashable {
    var row: RowID
    /// Nil for a collapsed row or a notice, which spans both sides.
    var side: DiffSide?
  }

  func documentDidChange() {
    elements = [:]
  }

  func textDidLoad(fileIndex: Int) {}

  /// The headers and cells of the tiled rows, top to bottom and old side first.
  func children() -> [Any] {
    guard let view else { return [] }
    let rows = view.model.document.rows
    var indexed: [(Int, Int, Any)] = []
    for header in view.tiledHeaderViews { indexed.append((header.rowIndex, 0, header)) }
    for rowView in view.tiledRowViews {
      let index = rowView.rowIndex
      let row = rows[index]
      switch row.kind {
      case .context, .change:
        // Unified, a row is one line, read from the side it draws.
        let drawn = view.unifiedSide(of: row)
        for side in DiffSide.allCases where row.cell(on: side) != nil && (drawn == nil || drawn == side) {
          indexed.append((index, side.index, element(row: index, side: side)))
        }
      case .collapsed, .notice:
        indexed.append((index, 0, element(row: index, side: nil)))
      case .fileHeader:
        continue
      }
    }
    // Inline threads follow their row, after both of its sides.
    for (row, attachment) in view.placedAttachmentViews { indexed.append((row, 3, attachment)) }
    indexed.sort { ($0.0, $0.1) < ($1.0, $1.1) }
    var live = Set<Key>()
    for (index, _, item) in indexed where item is DiffCellElement {
      let element = item as! DiffCellElement
      element.row = index
      live.insert(element.key)
    }
    // Keep elements for tiled rows only, so the cache stays the size of the viewport.
    elements = elements.filter { live.contains($0.key) }
    return indexed.map(\.2)
  }

  /// The element for the cursor, which assistive apps treat as focused.
  func focusedElement() -> DiffCellElement? {
    guard let view, let cursor = view.model.cursor, cursor.row < view.model.document.rows.count else { return nil }
    let row = view.model.document.rows[cursor.row]
    switch row.kind {
    case .context, .change: return element(row: cursor.row, side: cursor.side)
    case .collapsed, .notice: return element(row: cursor.row, side: nil)
    case .fileHeader: return nil
    }
  }

  func cursorDidMove() {
    // After the view has scrolled to the cursor, so its frame is on screen.
    DispatchQueue.main.async { [weak self] in
      guard let self, let view = self.view, let element = self.focusedElement() else { return }
      NSAccessibility.post(element: view, notification: .focusedUIElementChanged)
      NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
    }
  }

  private func element(row: Int, side: DiffSide?) -> DiffCellElement {
    guard let view else { preconditionFailure("No view") }
    let key = Key(row: view.model.document.rows[row].id, side: side)
    if let element = elements[key] {
      element.row = row
      return element
    }
    let element = DiffCellElement(owner: view, key: key, row: row)
    elements[key] = element
    return element
  }

  /// What VoiceOver reads for one side of a row, or for a row that spans both.
  static func description(row index: Int, side: DiffSide?, in view: DiffDocumentView) -> String {
    let model = view.model
    let row = model.document.rows[index]
    switch row.kind {
    case .collapsed:
      return String(view.collapsedLabel(index).drop { $0 == "\u{22EF}" || $0 == " " })
    case .notice:
      return view.noticeLabel(model.document.files[row.fileIndex])
    case .fileHeader:
      return view.header(forFile: row.fileIndex).accessibilityDescription
    case .context, .change:
      guard let side, let cell = row.cell(on: side) else { return "" }
      let sideName = side == .old ? "Old" : "New"
      let role =
        switch cell.role {
        case .context: ""
        case .added: ", added"
        case .removed: ", removed"
        }
      let text: String
      // What the screen shows, including the previous version's line while the new text loads.
      if let source = view.drawnLine(row: row, side: side) {
        let line = source.content.line(source.line)
        text = line.isEmpty ? "blank" : line
      } else if model.text(file: row.fileIndex, side: side).failed {
        text = "text could not be loaded"
      } else {
        text = "loading"
      }
      return "\(sideName) line \(cell.line)\(role): \(text)"
    }
  }
}

/// One side of one row, or a row spanning both sides, as an accessibility element.
///
/// `NSAccessibilityElement` is not isolated to the main actor, but assistive apps query it on the main
/// thread, so each method assumes the main actor to read the view.
nonisolated final class DiffCellElement: NSAccessibilityElement {
  private weak var owner: DiffDocumentView?
  let key: DiffAccessibility.Key
  var row: Int

  @MainActor
  init(owner: DiffDocumentView, key: DiffAccessibility.Key, row: Int) {
    self.owner = owner
    self.key = key
    self.row = row
    super.init()
  }

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
  override func accessibilityParent() -> Any? { owner }

  override func accessibilityValue() -> Any? {
    let (owner, row, side) = (owner, row, key.side)
    return MainActor.assumeIsolated { () -> String? in
      guard let owner, row < owner.model.document.rows.count else { return nil }
      return DiffAccessibility.description(row: row, side: side, in: owner)
    }
  }

  override func accessibilityFrame() -> NSRect {
    let (owner, row, side) = (owner, row, key.side)
    return MainActor.assumeIsolated {
      guard let owner, row < owner.layout.rowCount else { return .zero }
      var rect = CGRect(
        x: 0, y: owner.layout.top(of: row), width: owner.bounds.width, height: owner.layout.height(of: row))
      if let side {
        let column = owner.columns.side(side)
        rect.origin.x = column.minX
        rect.size.width = column.width
      }
      return NSAccessibility.screenRect(fromView: owner, rect: rect)
    }
  }

  override func isAccessibilityFocused() -> Bool {
    let (owner, row, side) = (owner, row, key.side)
    return MainActor.assumeIsolated {
      guard let owner, let cursor = owner.model.cursor, cursor.row == row else { return false }
      return side == nil || side == cursor.side
    }
  }

  /// A collapsed row offers its expansions as actions, the same as its buttons (see docs/ux.md, "Expanding
  /// context").
  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    let (owner, row) = (owner, row)
    let (expansions, generated, image) = MainActor.assumeIsolated { () -> ([ContextExpansion], Bool, Bool) in
      guard let owner, row < owner.model.document.rows.count else { return ([], false, false) }
      return (owner.model.expansions(forCollapsedRow: row), owner.model.isGeneratedNotice(row), owner.model.isImageNotice(row))
    }
    if generated { return [NSAccessibilityCustomAction(name: "Show Diff", target: self, selector: #selector(showDiff))] }
    if image { return [NSAccessibilityCustomAction(name: "Show Image", target: self, selector: #selector(showImage))] }
    guard !expansions.isEmpty else { return nil }
    return expansions.map { expansion in
      let selector =
        switch expansion {
        case .all: #selector(showAllHiddenLines)
        case .first: #selector(showFirstHiddenLines)
        case .last: #selector(showLastHiddenLines)
        }
      return NSAccessibilityCustomAction(name: expansion.title, target: self, selector: selector)
    }
  }

  @objc private func showDiff() -> Bool {
    let (owner, row) = (owner, row)
    return MainActor.assumeIsolated {
      guard let owner, owner.model.isGeneratedNotice(row) else { return false }
      owner.model.showGeneratedFile(row: row)
      return true
    }
  }

  @objc private func showImage() -> Bool {
    let (owner, row) = (owner, row)
    return MainActor.assumeIsolated {
      guard let owner, owner.model.isImageNotice(row) else { return false }
      owner.model.showImage(row: row)
      return true
    }
  }

  @objc private func showAllHiddenLines() -> Bool { showHiddenLines(.all) }
  @objc private func showFirstHiddenLines() -> Bool { showHiddenLines(.first(ContextExpansion.step)) }
  @objc private func showLastHiddenLines() -> Bool { showHiddenLines(.last(ContextExpansion.step)) }

  func showHiddenLines(_ expansion: ContextExpansion) -> Bool {
    let (owner, row) = (owner, row)
    return MainActor.assumeIsolated {
      guard let owner, row < owner.model.document.rows.count, owner.model.document.rows[row].kind == .collapsed else {
        return false
      }
      owner.model.expand(collapsedRow: row, expansion, movingCursor: true)
      return true
    }
  }

  /// Focusing a cell from an assistive app moves the cursor there.
  override func setAccessibilityFocused(_ focused: Bool) {
    let (owner, row, side) = (owner, row, key.side)
    MainActor.assumeIsolated {
      guard focused, let owner else { return }
      owner.model.click(row: row, side: side ?? owner.model.cursor?.side ?? .new)
    }
  }
}

extension DiffDocumentView {
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .group }
  override func accessibilityRoleDescription() -> String? { "diff" }

  override func accessibilityLabel() -> String? {
    let count = model.document.files.count
    return "Diff of \(count) \(count == 1 ? "file" : "files")"
  }

  override func accessibilityChildren() -> [Any]? { accessibility.children() }

  nonisolated override var accessibilityFocusedUIElement: Any? {
    nonisolated(unsafe) var element: Any?
    MainActor.assumeIsolated { element = accessibility.focusedElement() ?? self }
    return element
  }
}

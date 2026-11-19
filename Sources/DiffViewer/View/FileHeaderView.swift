import AppKit
import Git

/// What a file header shows.
struct FileHeaderContent: Equatable {
  var fileIndex: Int
  var statusCode: String
  var statusName: String
  var path: String
  /// Renames, copies, mode changes, untracked files, and sides too slow to highlight.
  var details: [String]
  /// Why the file is drawn uncoloured, when the highlighter gave up on it.
  var highlightNote: String?
  var added: Int
  var removed: Int

  /// `tooSlowToHighlight` lists the sides the highlighter gave up on, which are drawn uncoloured.
  init(file: DiffFile, fileIndex: Int, stats: FileStats, tooSlowToHighlight: [DiffSide] = []) {
    self.fileIndex = fileIndex
    statusCode = file.status.code
    path = file.path
    added = stats.added
    removed = stats.removed
    var details: [String] = []
    switch file.status {
    case .added: statusName = "Added"
    case .modified: statusName = "Modified"
    case .deleted: statusName = "Deleted"
    case let .renamed(from, _):
      statusName = "Renamed"
      details.append("from \(from)")
    case let .copied(from, _):
      statusName = "Copied"
      details.append("from \(from)")
    case .typeChanged: statusName = "Type changed"
    case .unmerged: statusName = "Unmerged"
    case .untracked: statusName = "Untracked"
    }
    if file.modeChanged, let old = file.old?.mode, let new = file.new?.mode {
      details.append("mode \(old) \u{2192} \(new)")
    }
    switch tooSlowToHighlight {
    case []: highlightNote = nil
    case [.old]: highlightNote = "old side uncoloured, too slow"
    case [.new]: highlightNote = "new side uncoloured, too slow"
    default: highlightNote = "uncoloured, too slow"
    }
    if let highlightNote { details.append(highlightNote) }
    self.details = details
  }

  /// One sentence for VoiceOver, such as "Modified file, Sources/Cart.swift, 3 lines added, 1 removed".
  var accessibilityDescription: String {
    var parts = ["\(statusName) file", path] + details
    if added > 0 || removed > 0 {
      parts.append("\(added) \(added == 1 ? "line" : "lines") added, \(removed) removed")
    }
    return parts.joined(separator: ", ")
  }
}

/// Lines added and removed in a file, counted from its rows.
struct FileStats: Equatable {
  var added = 0
  var removed = 0

  static func compute(_ document: DiffDocument) -> [FileStats] {
    document.lineCounts().map { FileStats(added: $0.added, removed: $0.removed) }
  }

}

/// A file's header: its status, path, and line counts. Headers are real views among the rows, and one
/// more sticks to the top of the viewport.
final class FileHeaderView: NSView {
  var rowIndex = 0
  var rowID: RowID?
  private(set) var content: FileHeaderContent?
  private var themeGeneration = -1
  /// The path's size. The status badge, details, and counts are a point smaller.
  var fontSize: CGFloat = DiffFont.defaultSize {
    didSet {
      guard fontSize != oldValue else { return }
      applyFonts()
      // The counts are an attributed string with its own font, so the next configure rebuilds them.
      themeGeneration = -1
    }
  }

  private let badge = NSTextField(labelWithString: "")
  private let path = NSTextField(labelWithString: "")
  private let details = NSTextField(labelWithString: "")
  private let counts = NSTextField(labelWithString: "")
  private let topLine = CALayer()
  private let bottomLine = CALayer()
  /// Starts a comment on the whole file.
  private let commentButton = NSButton()
  /// Called with the file's index when the comment button is clicked.
  var onComment: ((Int) -> Void)?
  /// Whether the header offers its comment button.
  var showsCommentButton = true {
    didSet { commentButton.isHidden = !showsCommentButton }
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.actions = ["position": NSNull(), "bounds": NSNull()]
    for line in [topLine, bottomLine] {
      line.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
      layer?.addSublayer(line)
    }
    badge.alignment = .center
    badge.wantsLayer = true
    badge.layer?.cornerRadius = 4
    path.lineBreakMode = .byTruncatingHead
    details.lineBreakMode = .byTruncatingMiddle
    counts.alignment = .right
    applyFonts()
    for label in [badge, path, details, counts] {
      label.setAccessibilityElement(false)
      addSubview(label)
    }
    commentButton.isBordered = false
    commentButton.bezelStyle = .regularSquare
    commentButton.imagePosition = .imageOnly
    commentButton.image = NSImage(systemSymbolName: "plus.bubble", accessibilityDescription: "Comment on this file")
    commentButton.toolTip = "Comment on this file"
    commentButton.target = self
    commentButton.action = #selector(commentClicked)
    addSubview(commentButton)
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }

  private var smallSize: CGFloat { fontSize - 1 }

  private func applyFonts() {
    badge.font = .monospacedSystemFont(ofSize: smallSize, weight: .bold)
    path.font = .systemFont(ofSize: fontSize, weight: .semibold)
    details.font = .systemFont(ofSize: smallSize)
    counts.font = .monospacedDigitSystemFont(ofSize: smallSize, weight: .medium)
    // The button's symbol grows with larger text, and keeps its usual size otherwise.
    commentButton.symbolConfiguration =
      fontSize > DiffFont.defaultSize ? NSImage.SymbolConfiguration(pointSize: fontSize + 1, weight: .regular) : nil
    needsLayout = true
  }

  func configure(_ content: FileHeaderContent, theme: ResolvedTheme) {
    guard content != self.content || theme.generation != themeGeneration else { return }
    self.content = content
    themeGeneration = theme.generation
    let palette = theme.palette
    layer?.backgroundColor = theme.cg(palette.headerBackground)
    topLine.backgroundColor = theme.cg(palette.separator)
    bottomLine.backgroundColor = theme.cg(palette.separator)
    commentButton.contentTintColor = palette.secondaryText.nsColor
    badge.stringValue = content.statusCode
    badge.textColor = palette.secondaryText.nsColor
    badge.layer?.backgroundColor = theme.cg(palette.separator).copy(alpha: 0.5)
    path.stringValue = content.path
    path.textColor = palette.text.nsColor
    details.stringValue = ([content.statusName] + content.details).joined(separator: " \u{00B7} ")
    // A path keeps both ends in the middle. A note on highlighting reads from its start, so a narrow header
    // still says why the file is uncoloured.
    details.lineBreakMode = content.highlightNote == nil ? .byTruncatingMiddle : .byTruncatingTail
    // The whole path and details, for a header too narrow to show them. The comment button keeps its own.
    toolTip = ([content.path, content.statusName] + content.details).joined(separator: " \u{00B7} ")
    details.textColor = palette.secondaryText.nsColor
    let counts = NSMutableAttributedString()
    let font = NSFont.monospacedDigitSystemFont(ofSize: smallSize, weight: .medium)
    if content.added > 0 {
      counts.append(NSAttributedString(string: "+\(content.added)", attributes: [.foregroundColor: palette.addedMark.nsColor, .font: font]))
    }
    if content.removed > 0 {
      if counts.length > 0 { counts.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
      counts.append(NSAttributedString(string: "\u{2212}\(content.removed)", attributes: [.foregroundColor: palette.removedMark.nsColor, .font: font]))
    }
    self.counts.attributedStringValue = counts
    setAccessibilityValue(content.accessibilityDescription)
    setAccessibilityLabel(nil)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let height = bounds.height
    topLine.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
    bottomLine.frame = CGRect(x: 0, y: height - 1, width: bounds.width, height: 1)
    // 16 and 22 points at the standard size, as before the size could change.
    let labelHeight = max(16, ceil(path.font.map { $0.ascender - $0.descender + $0.leading } ?? 16) + 1)
    let y = floor((height - labelHeight) / 2)
    let badgeWidth = max(20, ceil(badge.attributedStringValue.size().width) + 8)
    badge.frame = CGRect(x: 10, y: y, width: badgeWidth, height: labelHeight)
    let buttonSize = max(22, labelHeight + 6)
    commentButton.frame = CGRect(
      x: bounds.width - buttonSize - 8, y: floor((height - buttonSize) / 2), width: buttonSize, height: buttonSize)
    let countsWidth = ceil(counts.attributedStringValue.size().width) + 4
    counts.frame = CGRect(x: commentButton.frame.minX - countsWidth - 6, y: y, width: countsWidth, height: labelHeight)
    let pathX = badge.frame.maxX + 8
    let available = max(0, counts.frame.minX - pathX - 12)
    let pathWidth = min(available, ceil(path.attributedStringValue.size().width) + 4)
    path.frame = CGRect(x: pathX, y: y, width: pathWidth, height: labelHeight)
    let detailsX = path.frame.maxX + 8
    details.frame = CGRect(x: detailsX, y: y + 1, width: max(0, counts.frame.minX - detailsX - 8), height: labelHeight)
  }

  /// Headers among the rows let clicks fall through to the document view. The sticky header takes them,
  /// so a click on it never lands on the row underneath.
  var takesClicks = false

  override func hitTest(_ point: NSPoint) -> NSView? {
    // The comment button always takes its clicks.
    if let hit = super.hitTest(point), hit === commentButton || hit.isDescendant(of: commentButton) { return hit }
    return takesClicks ? super.hitTest(point).map { _ in self } : nil
  }

  override func mouseDown(with event: NSEvent) {}

  @objc private func commentClicked() {
    guard let content else { return }
    onComment?(content.fileIndex)
  }
}

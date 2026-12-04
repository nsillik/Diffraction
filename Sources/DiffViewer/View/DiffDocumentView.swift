import AppKit
import Git
import Highlighting
import OSLog

nonisolated private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "diff-view")

/// The scroll view's document view. It is as tall as every row, but holds views only for the rows near the
/// viewport: recycled row views for lines, collapsed regions, and notices, and header views for files.
///
/// Rows are positioned from ``RowLayout``'s prefix sums. A row draws when it enters the viewport or when
/// something it shows changes, such as text arriving, the cursor, or the selection. Scrolling sideways
/// moves each row's text layers instead of redrawing them.
final class DiffDocumentView: NSView {
  private(set) var model: DiffViewModel
  weak var scrollView: DiffScrollView?
  private(set) var metrics: DiffMetrics
  private(set) var renderer: DiffRenderer
  var layout: RowLayout
  private(set) var columns: ColumnLayout
  private var stats: [FileStats] = []
  private var headerContents: [FileHeaderContent?] = []
  private var largestLineNumber = 1

  /// How far both sides' text is scrolled to the left.
  private(set) var horizontalOffset: CGFloat = 0
  /// The widest line of any loaded file, in points, which bounds sideways scrolling.
  private var widestLine: CGFloat = 0
  private var widestLineOfFile: [Int: CGFloat] = [:]

  private var rowViews: [RowID: RowView] = [:]
  private var headerViews: [RowID: FileHeaderView] = [:]
  private var rowPool: [RowView] = []
  private var headerPool: [FileHeaderView] = []
  /// Views among the rows, by attachment id. They are never recycled, so their focus and text survive.
  var attachmentViews: [String: any InlineAttachmentView] = [:]
  /// Each attachment's row in the document on screen, or `RowLayout.aboveFirstRow`. Missing when its file
  /// is not in the document.
  var attachmentRows: [String: Int] = [:]
  var fileIndexByPath: [String: Int] = [:]
  /// The `+` shown in the gutter of the line under the pointer.
  let gutterButton = GutterCommentButton()
  private var themeGeneration = 0
  /// The popover that says why a line cannot take a comment, while it shows.
  var explanation: NSPopover?
  /// The current search match VoiceOver last heard about.
  private var announcedMatch: Int?
  private var announcedHiddenRow: Int?
  let accessibility = DiffAccessibility()

  /// Rows beyond the viewport kept tiled, so a small scroll shows rows that are already drawn.
  private let overscan: CGFloat = 240
  /// The most rows one tile lays out. A tall screen at the smallest text size shows a few hundred, so more
  /// means a bug, which then draws part of the viewport instead of hanging (issue #62).
  var maximumTiledRows = 2_000
  /// Whether a tile was cut to ``maximumTiledRows``, so the fault is logged once.
  private var reportedTilingCap = false
  /// True after the view leaves its window, until it is shown again. Meanwhile its model does not tell it
  /// anything, so it catches up when it returns.
  private(set) var isDetached = false
  /// Counters for measurements and tests: row view updates, tiling passes, and replacements shown.
  private(set) var rowUpdates = 0
  private(set) var tileCount = 0
  private(set) var replacements = 0
  /// True while a replacement swaps the layout, so nothing tiles at the old scroll position.
  private var isReplacing = false
  /// Whether long lines wrap to the width of their column (issue #44). Off, they scroll sideways.
  var wrapsLines = false {
    didSet {
      guard wrapsLines != oldValue else { return }
      horizontalOffset = 0
      rewrap()
      tile(forceUpdate: true)
    }
  }
  /// Each row's visual lines while lines wrap, by row. Empty when they don't.
  var lineCounts: [Int32] = []
  /// The rows of a long document being counted off the main actor.
  var wrapTask: Task<Void, Never>?
  /// Counts each recount, so a count that finishes after another started is dropped.
  var wrapGeneration = 0
  /// Wrapped lines drawn or hit-tested, by text and columns.
  var wrapCache: [WrapKey: WrappedLine] = [:]
  /// Files whose text arrived while the rows were counted off the main actor, counted again when it is done.
  var filesLoadedWhileCounting: Set<Int> = []

  /// After a font change, the row being read and how far below the reading line it sits. Threads take their
  /// new heights after the change, so the place is held while they grow, until the reader scrolls or moves the
  /// cursor, or the document changes.
  var heldPlace: (row: Int, offset: CGFloat)?

  init(model: DiffViewModel, font: DiffFont = .standard, wrapsLines: Bool = false) {
    self.model = model
    let metrics = DiffMetrics(font: font)
    self.metrics = metrics
    let theme = ResolvedTheme(
      appearance: NSApp?.effectiveAppearance ?? NSAppearance(named: .aqua)!,
      increaseContrast: DiffScrollView.increasesContrast, generation: 0)
    renderer = DiffRenderer(metrics: metrics, theme: theme)
    layout = RowLayout(document: model.document, metrics: metrics.rows)
    columns = ColumnLayout(width: 0, largestLineNumber: 1, metrics: metrics)
    self.wrapsLines = wrapsLines
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    gutterButton.isHidden = true
    if font.size > DiffFont.defaultSize {
      gutterButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: font.size, weight: .regular)
    }
    gutterButton.target = self
    gutterButton.action = #selector(gutterButtonClicked)
    addSubview(gutterButton)
    accessibility.view = self
    documentDidChange()
    model.view = self
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() {
    layer?.backgroundColor = renderer.theme.cg(renderer.theme.palette.background)
  }

  /// Shows a different model, such as a new window's.
  func setModel(_ model: DiffViewModel) {
    guard model !== self.model else { return }
    // Another model's attachments have their own views, even where their ids match.
    for view in attachmentViews.values { view.removeFromSuperview() }
    attachmentViews = [:]
    // The previous model no longer tells this view about its text, which this view no longer shows.
    if self.model.view === self { self.model.view = nil }
    self.model = model
    if !isDetached { model.view = self }
    heldPlace = nil
    documentDidChange()
  }

  /// Draws the diff in another font or size. Every row and header redraws, and the reader keeps their place:
  /// the cursor's row stays where it was on screen if it was there, and otherwise the top row does.
  func setFont(_ font: DiffFont) {
    guard font != metrics.diffFont else { return }
    // Where the reader reads, below the sticky header as tall as it was.
    let reading = scrollView?.readingViewport
    metrics = DiffMetrics(font: font)
    renderer.setMetrics(metrics)
    gutterButton.symbolConfiguration =
      font.size > DiffFont.defaultSize ? NSImage.SymbolConfiguration(pointSize: font.size, weight: .regular) : nil
    // Bitmaps are keyed by what they show, not by the font, so every row forgets what it drew.
    for view in rowViews.values { view.reset() }
    heldPlace = replaceKeepingPlace(previousCursor: model.cursor, reading: reading, newRow: { $0 })
  }

  // MARK: Document

  private func documentDidChange() {
    syncAttachmentViews()
    rebuildLayout()
    for view in rowViews.values { recycle(view) }
    for view in headerViews.values { recycle(view) }
    rowViews = [:]
    headerViews = [:]
    accessibility.documentDidChange()
    tile()
    scrollView?.documentDidChange()
  }

  /// Lays out the model's document. Views stay where they are until the next tile.
  private func rebuildLayout() {
    let document = model.document
    largestLineNumber = document.files.reduce(1) { max($0, $1.old?.lineCount ?? 0, $1.new?.lineCount ?? 0) }
    // The columns decide where lines wrap.
    updateColumns()
    layout = RowLayout(document: document, metrics: metrics.rows)
    recountLines()
    layout.setLineCounts(lineCounts)
    stats = FileStats.compute(document)
    headerContents = Array(repeating: nil, count: document.files.count)
    fileIndexByPath = Dictionary(
      document.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
    resolveAttachmentRows()
    layout.setExtras(attachmentExtras())
    widestLineOfFile = [:]
    widestLine = 0
    for fileIndex in document.files.indices { measureWidestLine(fileIndex) }
    horizontalOffset = min(horizontalOffset, maximumHorizontalOffset)
    updateColumns()
    resizeToFit()
    positionAttachments()
  }

  /// Shows a replacement document without moving the reader.
  ///
  /// The anchor is the cursor's row if it was on screen, and otherwise the top visible row. `newRow` finds
  /// the anchor's row in the new document, which then sits at the same height on screen. The view tiles
  /// once, after the scroll position is restored, so no row is drawn at the old position first.
  ///
  /// Returns the anchor's new row and its distance below the reading line.
  @discardableResult
  private func replaceKeepingPlace(
    previousCursor: DiffCursor?, anchorOnTop: Bool = false, reading: CGRect? = nil, newRow: (Int) -> Int?
  ) -> (row: Int, offset: CGFloat)? {
    guard let scrollView else {
      documentDidChange()
      return nil
    }
    let reading = reading ?? scrollView.readingViewport
    var anchor: (old: Int, new: Int)?
    // The cursor's row itself must be on screen. Its slot also holds the threads below it, such as an open
    // composer, which may run past the bottom.
    if !anchorOnTop, let previousCursor, let cursor = model.cursor, previousCursor.row < layout.rowCount,
      layout.top(of: previousCursor.row) >= reading.minY, layout.bottom(of: previousCursor.row) <= reading.maxY
    {
      anchor = (previousCursor.row, cursor.row)
    } else if let top = layout.row(at: reading.minY), let new = newRow(top) {
      anchor = (top, new)
    }
    // Measured from the reading line below the sticky header, whose height changes with the font.
    let offset = anchor.map { layout.top(of: $0.old) - reading.minY }
    isReplacing = true
    rebuildLayout()
    accessibility.documentDidChange()
    if let anchor, let offset, anchor.new < layout.rowCount {
      scrollView.scroll(toVisibleTop: layout.top(of: anchor.new) - offset - metrics.rows.headerHeight, forCommand: true)
    }
    isReplacing = false
    replacements += 1
    tile(forceUpdate: true)
    scrollView.documentDidChange()
    guard let anchor, let offset, anchor.new < layout.rowCount else { return nil }
    return (anchor.new, offset)
  }

  /// Scrolls so the held row sits where it was below the reading line.
  func restoreHeldPlace() {
    guard let heldPlace, let scrollView, heldPlace.row < layout.rowCount else { return }
    scrollView.scroll(
      toVisibleTop: layout.top(of: heldPlace.row) - heldPlace.offset - metrics.rows.headerHeight, forCommand: true)
  }

  private func updateColumns() {
    columns = ColumnLayout(
      width: bounds.width, largestLineNumber: largestLineNumber, metrics: metrics, unified: model.isUnified)
  }

  /// Makes the view as tall as its rows and as wide as the clip view.
  func resizeToFit() {
    let width = scrollView?.contentView.bounds.width ?? bounds.width
    let size = NSSize(width: width, height: layout.height)
    if frame.size != size { setFrameSize(size) }
  }

  override func setFrameSize(_ newSize: NSSize) {
    let widthChanged = newSize.width != frame.width
    super.setFrameSize(newSize)
    if widthChanged {
      let wrapped = (wrapColumns(.old), wrapColumns(.new))
      updateColumns()
      horizontalOffset = min(horizontalOffset, maximumHorizontalOffset)
      // Lines wrap again to the new width.
      if wrapsLines, wrapped != (wrapColumns(.old), wrapColumns(.new)) { rewrap() }
      positionAttachments()
      tile(forceUpdate: true)
    }
  }

  func header(forFile index: Int) -> FileHeaderContent {
    if let content = headerContents[index] { return content }
    let content = FileHeaderContent(
      file: model.document.files[index], fileIndex: index, stats: stats[index],
      tooSlowToHighlight: model.sidesTooSlowToHighlight(file: index))
    headerContents[index] = content
    return content
  }

  /// Rebuilds a file's header after its text or colours arrive, which can add a detail, and redraws the
  /// headers that show it.
  private func refreshHeader(forFile index: Int) {
    guard headerContents.indices.contains(index), let previous = headerContents[index] else { return }
    headerContents[index] = nil
    let content = header(forFile: index)
    guard content != previous else { return }
    for view in headerViews.values where model.document.rows[view.rowIndex].fileIndex == index {
      view.configure(content, theme: renderer.theme)
    }
    scrollView?.updateStickyHeader()
  }

  // MARK: Tiling

  /// The part of the document under the scroll view, including what shows through the toolbar.
  ///
  /// It is empty outside a window or a scroll view. It never falls back to `visibleRect`, which is
  /// unbounded for a view outside any window, so tiling it would lay out every row of the document (issue #62).
  var tilingRect: CGRect {
    guard let scrollView, window != nil, scrollView.documentView === self else { return .zero }
    return scrollView.contentView.bounds
  }

  /// Places views for the rows near the viewport, reusing views of rows that left it.
  ///
  /// A row that stays in view keeps its view and only moves. A new row's view is drawn. With
  /// `forceUpdate`, every row is brought up to date, such as after the cursor moves.
  func tile(forceUpdate: Bool = false) {
    guard !isReplacing else { return }
    tileCount += 1
    let activity = ActivityLog.shared.begin("laying out rows")
    defer { ActivityLog.shared.end(activity) }
    guard !layout.isEmpty, bounds.width > 0 else {
      for view in rowViews.values { recycle(view) }
      rowViews = [:]
      return
    }
    let rect = tilingRect
    guard rect.height > 0 else { return }
    var range = layout.rows(overlapping: rect.minY - overscan, rect.maxY + overscan)
    if range.count > maximumTiledRows {
      if !reportedTilingCap {
        reportedTilingCap = true
        logger.fault(
          "Tiling \(range.count) rows in \(rect.debugDescription, privacy: .public); laying out the first \(self.maximumTiledRows)")
      }
      range = range.lowerBound..<(range.lowerBound + maximumTiledRows)
    }
    let rows = model.document.rows
    var keptRows: [RowID: RowView] = [:]
    var keptHeaders: [RowID: FileHeaderView] = [:]
    keptRows.reserveCapacity(range.count)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for index in range {
      let row = rows[index]
      let frame = CGRect(x: 0, y: layout.top(of: index), width: bounds.width, height: layout.height(of: index))
      if row.kind == .fileHeader {
        let view = headerViews.removeValue(forKey: row.id) ?? dequeueHeader()
        view.rowIndex = index
        view.rowID = row.id
        if view.frame != frame { view.frame = frame }
        view.fontSize = metrics.headerFontSize
        view.showsCommentButton = model.allowsComments && model.fileCommentRestriction(row.fileIndex) == nil
        view.configure(header(forFile: row.fileIndex), theme: renderer.theme)
        keptHeaders[row.id] = view
        continue
      }
      let existing = rowViews.removeValue(forKey: row.id)
      let view = existing ?? dequeueRow()
      let moved = view.rowIndex != index
      view.rowIndex = index
      view.rowID = row.id
      if view.frame != frame { view.frame = frame }
      // A kept row can still show new line numbers, after lines were inserted above it in its file.
      if existing == nil || forceUpdate || moved {
        update(view)
      } else if frame.height > DiffRenderer.maximumWholeTextHeight, view.needsTextReveal(visibleSpan(ofRow: index)) {
        // A very tall wrapped row draws the part near the viewport, which scrolling moves.
        view.revealText(
          visibleSpan(ofRow: index), content: content(forRow: index), renderer: renderer, typeset: typesetLine)
      }
      keptRows[row.id] = view
    }
    for view in rowViews.values { recycle(view) }
    for view in headerViews.values { recycle(view) }
    rowViews = keptRows
    headerViews = keptHeaders
    CATransaction.commit()
    scrollView?.updateStickyHeader()
    updateGutterButton()
    reportViewport()
  }

  private func dequeueRow() -> RowView {
    if let view = rowPool.popLast() {
      view.isHidden = false
      return view
    }
    let view = RowView(frame: .zero)
    addSubview(view, positioned: .below, relativeTo: nil)
    return view
  }

  private func dequeueHeader() -> FileHeaderView {
    if let view = headerPool.popLast() {
      view.isHidden = false
      return view
    }
    let view = FileHeaderView(frame: .zero)
    view.onComment = { [weak self] file in self?.model.commentOnFile(file) }
    view.showsCommentButton = model.allowsComments
    addSubview(view, positioned: .below, relativeTo: gutterButton)
    return view
  }

  private func recycle(_ view: RowView) {
    view.isHidden = true
    view.rowID = nil
    view.reset()
    rowPool.append(view)
  }

  private func recycle(_ view: FileHeaderView) {
    view.isHidden = true
    view.rowID = nil
    headerPool.append(view)
  }

  /// Brings every tiled row up to date, for changes that can affect any of them.
  func updateVisibleRows() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for view in rowViews.values { update(view) }
    for view in headerViews.values {
      view.configure(header(forFile: model.document.rows[view.rowIndex].fileIndex), theme: renderer.theme)
    }
    CATransaction.commit()
    scrollView?.updateStickyHeader()
  }

  private func updateRows(where predicate: (Int) -> Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for view in rowViews.values where predicate(view.rowIndex) { update(view) }
    CATransaction.commit()
  }

  private func update(_ view: RowView) {
    rowUpdates += 1
    view.update(
      content(forRow: view.rowIndex), horizontalOffset: horizontalOffset, scrollableWidth: scrollableTextWidth,
      renderer: renderer, visible: visibleSpan(ofRow: view.rowIndex), typeset: typesetLine)
  }

  /// The part of a row under the scroll view, from the row's top. A row off screen gives its first line.
  func visibleSpan(ofRow index: Int) -> Range<CGFloat> {
    let top = layout.top(of: index)
    let height = layout.height(of: index)
    let rect = tilingRect
    let lower = min(max(0, rect.minY - top), height)
    let upper = min(max(lower, rect.maxY - top), height)
    if upper > lower { return lower..<upper }
    // Off screen, the end nearest the viewport: the last line of a row above it, and the first of one below.
    let line = min(height, metrics.lineHeight)
    return lower > 0 ? (height - line)..<height : 0..<line
  }

  /// Tells the model which rows are wholly visible, so it can load text near them.
  func reportViewport() {
    guard let scrollView else { return }
    let viewport = scrollView.readingViewport
    let visible = layout.rows(within: viewport.minY, viewport.maxY)
    let reading = layout.readingRow(
      viewportTop: viewport.minY, height: viewport.height, fraction: DiffViewModel.readingLine
    ).map(layout.file(of:))
    model.viewportChanged(visibleRows: visible, readingFile: reading, byUser: !scrollView.isScrollingForCommand)
  }

  // MARK: Row content

  var isFocused: Bool {
    window?.firstResponder === self && window?.isKeyWindow == true
  }

  func content(forRow index: Int) -> RowContent {
    let document = model.document
    let row = document.rows[index]
    let height = layout.height(of: index)
    var content = RowContent(
      kind: row.kind, size: CGSize(width: bounds.width, height: height), top: layout.top(of: index), columns: columns,
      cursor: model.cursor?.row == index ? model.cursor?.side : nil, focused: isFocused)
    switch row.kind {
    case .context, .change:
      if let drawn = unifiedSide(of: row) {
        content.unified = DiffRenderer.UnifiedNumbers(old: row.oldLine, new: row.newLine)
        let cell = side(of: row, index: index, side: drawn, height: height)
        if drawn == .old { content.old = cell } else { content.new = cell }
      } else {
        content.old = side(of: row, index: index, side: .old, height: height)
        content.new = side(of: row, index: index, side: .new, height: height)
      }
    case .collapsed:
      content.label = collapsedLabel(index)
      content.buttons = model.expansions(forCollapsedRow: index).map(RowButton.expand)
    case .notice:
      content.label = noticeLabel(document.files[row.fileIndex])
      if model.isGeneratedNotice(index) { content.buttons = [model.isLFSNotice(index) ? .showPointerDiff : .showDiff] }
      if model.isImageNotice(index) { content.buttons = [.showImage] }
    case .fileHeader:
      break
    }
    return content
  }

  /// Unified, the side a line row draws: its only side for a change, and the new side for context, whose
  /// two sides show the same line. Nil side by side.
  func unifiedSide(of row: DiffRow) -> DiffSide? {
    guard columns.unified, row.kind == .context || row.kind == .change else { return nil }
    return row.newLine != nil ? .new : .old
  }

  private func side(of row: DiffRow, index: Int, side: DiffSide, height: CGFloat) -> RowContent.Side? {
    guard let cell = row.cell(on: side) else { return nil }
    let content: DiffRenderer.TextContent
    var marks: [DiffRenderer.TextMark] = []
    var selection: Range<Int>?
    var continues = false
    if let source = drawnLine(row: row, side: side) {
      let key = TypesetCache.Key(blob: source.content.id, line: source.line, highlighted: source.highlight != nil)
      // What the line draws: its bytes and colours. A refresh that changes the file elsewhere gives the
      // line a new blob but the same fingerprint, so its bitmap is kept.
      var hasher = Hasher()
      source.content.lineBytes(source.line).withUnsafeBytes { hasher.combine(bytes: $0) }
      hasher.combine(source.highlight != nil)
      for run in source.highlight?.runs(line: source.line) ?? [] {
        hasher.combine(run.start)
        hasher.combine(run.length)
        hasher.combine(run.style)
      }
      content = .line(DiffRenderer.Line(key: key, fingerprint: hasher.finalize()))
      // Changed words are marked only on the line's own text, not on a previous version shown meanwhile.
      if model.text(file: row.fileIndex, side: side).content != nil {
        let style: DiffRenderer.TextMark.Style = side == .old ? .removedWord : .addedWord
        marks = model.wordChanges(row, side: side).map { DiffRenderer.TextMark(range: $0, style: style) }
        marks += model.searchMarks(row: index, side: side)
      }
      // Unified, a context row shows both sides' line, so a selection on either side covers it.
      if let selected = model.selection, selected.side == side || (columns.unified && row.kind == .context),
        selected.rows.contains(index)
      {
        let length = typesetLine(key)?.length ?? 0
        selection = selected.range(onRow: index, lineLength: length)
        continues = selected.continuesPastEnd(ofRow: index)
      }
    } else if model.text(file: row.fileIndex, side: side).failed {
      content = .failed
    } else {
      content = .placeholder(line: cell.line)
    }
    return RowContent.Side(
      line: cell.line, role: cell.role,
      text: DiffRenderer.TextKey(
        content: content, marks: marks, selection: selection, selectionContinues: continues, focused: isFocused,
        height: height, theme: renderer.theme.generation, wrap: wrap(row: row, side: side)))
  }

  /// The text a side of a row draws: its own line, or while that has not arrived, the same line of the
  /// previous version (see ``DiffViewModel/Fallback``).
  func drawnLine(row: DiffRow, side: DiffSide) -> (content: FileContent, line: Int, highlight: HighlightedText?)? {
    guard let line = row.line(on: side) else { return nil }
    let text = model.text(file: row.fileIndex, side: side)
    if let content = text.content {
      return line <= content.lineCount ? (content, line, text.highlight) : nil
    }
    if let fallback = text.fallback, let previous = fallback.line(forCurrent: line), previous <= fallback.content.lineCount {
      return (fallback.content, previous, fallback.highlight)
    }
    return nil
  }

  func typesetLine(_ key: TypesetCache.Key) -> TypesetLine? {
    guard let source = model.textSource(blob: key.blob), key.line <= source.content.lineCount else { return nil }
    return renderer.typeset.line(key) {
      let runs = key.highlighted ? (source.highlight?.runs(line: key.line) ?? []) : []
      // A native string from the bytes, not a bridged Swift string, so UTF-16 access does not transcode.
      let bytes = source.content.lineBytes(key.line)
      let text =
        bytes.withUnsafeBufferPointer { buffer in
          // An empty line's buffer can have no address.
          buffer.baseAddress.flatMap { NSString(bytes: $0, length: buffer.count, encoding: NSUTF8StringEncoding) }
        }
        ?? (source.content.line(key.line) as NSString)
      return TypesetLine(text: text, runs: runs, attributes: renderer.attributes)
    }
  }

  /// The button of a collapsed row under a point, if any.
  func collapsedButton(at point: CGPoint, row index: Int) -> ContextExpansion? {
    let x = point.x - columns.gutterWidth - metrics.textInset
    let y = point.y - layout.top(of: index)
    let drawn = renderer.collapsedLayout(
      label: collapsedLabel(index), buttons: model.expansions(forCollapsedRow: index).map(RowButton.expand),
      height: layout.height(of: index))
    guard case let .expand(expansion) = drawn.buttons.first(where: { $0.frame.contains(CGPoint(x: x, y: y)) })?.button
    else { return nil }
    return expansion
  }

  func collapsedLabel(_ index: Int) -> String {
    let hidden = model.document.hiddenLines(collapsedRow: index)
    let count = hidden.old?.count ?? hidden.new?.count ?? 0
    let noun = count == 1 ? "unchanged line" : "unchanged lines"
    func span(_ range: ClosedRange<Int>) -> String {
      range.count == 1 ? "\(range.lowerBound)" : "\(range.lowerBound)\u{2013}\(range.upperBound)"
    }
    let where_: String =
      switch (hidden.old, hidden.new) {
      case let (old?, new?) where old == new: " (\(span(old)))"
      case let (old?, new?): " (old \(span(old)), new \(span(new)))"
      case let (old?, nil): " (\(span(old)))"
      case let (nil, new?): " (\(span(new)))"
      case (nil, nil): ""
      }
    // A search counts what each collapsed row hides, so a match is never only out of sight.
    let matches = model.hiddenMatches[index].map { "  \u{00B7}  \($0 == 1 ? "1 match" : "\($0.formatted()) matches")" } ?? ""
    return "\u{22EF}  \(count.formatted()) \(noun)\(where_)\(matches)"
  }

  func noticeLabel(_ file: DiffFile) -> String {
    let bytes = { (count: Int) in ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file) }
    switch file.content {
    case .binary:
      if let format = file.imageFormat { return "\(format.rawValue.uppercased()) image." }
      return "Binary file not shown."
    case let .tooLarge(byteCount):
      if let format = file.imageFormat { return "\(format.rawValue.uppercased()) image (\(bytes(byteCount)))." }
      return "File not shown, because it is too large (\(bytes(byteCount)))."
    case let .untrackedDirectory(fileCount, byteCount):
      return "Untracked directory of \(fileCount.formatted()) files (\(bytes(byteCount))), collapsed."
    case .submodule:
      let old = file.old?.blob?.short ?? "none"
      let new = file.new?.blob?.short ?? "none"
      return "Submodule changed from \(old) to \(new)."
    case .unavailable: return "Content not available locally, and not fetched."
    case let .generated(added, removed):
      // Zero counts are left out, as the header leaves them out.
      let counts = [added > 0 ? "+\(added.formatted())" : nil, removed > 0 ? "\u{2212}\(removed.formatted())" : nil]
      return "Generated file, collapsed: " + (counts.compactMap { $0 }.joined(separator: " ").nonEmpty ?? "no changed lines")
    case .unmerged: return "Unresolved merge conflict. Resolve it to see the staged change."
    case let .lfs(old, new):
      if let format = file.imageFormat { return "\(format.rawValue.uppercased()) image in Git LFS." }
      func describe(_ pointer: LFSPointer) -> String { "\(bytes(pointer.size)) (\(pointer.shortOID))" }
      let sides = [old, new].compactMap { $0 }.map(describe).joined(separator: " \u{2192} ")
      return "Stored in Git LFS: \(sides)."
    case .text: return ""
    }
  }

  // MARK: Horizontal scrolling

  /// The width text can scroll through: the widest loaded line plus its inset.
  var scrollableTextWidth: CGFloat { max(widestLine, columns.text(.old).width) }

  var maximumHorizontalOffset: CGFloat {
    // Wrapped lines fit their column.
    guard !wrapsLines else { return 0 }
    return max(0, widestLine - min(columns.text(.old).width, columns.text(.new).width))
  }

  /// Scrolls both sides' text sideways. Rows move their text layers and redraw nothing, unless a very
  /// long line needs a new window.
  func scrollHorizontally(to offset: CGFloat) {
    let offset = min(max(0, offset), maximumHorizontalOffset).rounded()
    guard offset != horizontalOffset else { return }
    horizontalOffset = offset
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for view in rowViews.values {
      view.scrollText(
        to: offset, content: content(forRow: view.rowIndex), scrollableWidth: scrollableTextWidth, renderer: renderer,
        typeset: typesetLine)
    }
    CATransaction.commit()
  }

  private func measureWidestLine(_ fileIndex: Int) {
    let document = model.document
    var widest = 0
    for side in DiffSide.allCases {
      guard let content = model.text(file: fileIndex, side: side).content else { continue }
      for index in document.files[fileIndex].rows {
        guard let line = document.rows[index].cell(on: side)?.line, line <= content.lineCount else { continue }
        widest = max(widest, content.lineBytes(line).count)
      }
    }
    guard widest > 0 else { return }
    // Bytes over-count characters outside ASCII, which only lets the reader scroll a little further.
    let width = CGFloat(widest) * metrics.advance + metrics.textInset * 2
    widestLineOfFile[fileIndex] = width
    widestLine = max(widestLine, width)
  }

  // MARK: Appearance

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // Every observer is removed first, so moving between windows never adds one twice.
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    guard let window else {
      detachFromModel()
      return
    }
    reattachToModel()
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(focusChanged), name: name, object: window)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(systemColorsChanged), name: NSColor.systemColorsDidChangeNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(systemColorsChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    viewDidChangeBackingProperties()
    resolveTheme()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    let scale = window?.backingScaleFactor ?? 2
    guard scale != renderer.scale else { return }
    renderer.scale = scale
    resetRows()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    resolveTheme()
  }

  @objc func systemColorsChanged() { resolveTheme() }

  @objc private func focusChanged() { updateVisibleRows() }

  /// Resolves colours for the current appearance, and redraws every row only if they changed.
  private func resolveTheme() {
    let theme = ResolvedTheme(
      appearance: effectiveAppearance, increaseContrast: DiffScrollView.increasesContrast,
      generation: themeGeneration + 1)
    guard !theme.drawsLike(renderer.theme) else { return }
    themeGeneration += 1
    renderer.setTheme(theme)
    // The background shows around inline threads, so it changes with the theme at once.
    layer?.backgroundColor = theme.cg(theme.palette.background)
    needsDisplay = true
    updateVisibleRows()
  }

  private func resetRows() {
    for view in rowViews.values { view.reset() }
    tile(forceUpdate: true)
  }

  // MARK: Leaving the window

  /// A view outside a window shows nothing, so it stops hearing from its model and drops its row views.
  ///
  /// SwiftUI can keep a view alive after removing it, such as the review's diff while the changes since a
  /// round show. Its model still loads text for re-anchoring and refreshes, and each change would lay out a
  /// view nobody sees (issue #62).
  private func detachFromModel() {
    guard !isDetached else { return }
    isDetached = true
    if model.view === self { model.view = nil }
    wrapGeneration += 1
    wrapTask?.cancel()
    wrapTask = nil
    explanation?.close()
    explanation = nil
    for view in rowViews.values { recycle(view) }
    for view in headerViews.values { recycle(view) }
    rowViews = [:]
    headerViews = [:]
    // The pools hold drawn bitmaps, which a view nobody sees has no use for.
    for view in rowPool { view.removeFromSuperview() }
    for view in headerPool { view.removeFromSuperview() }
    rowPool = []
    headerPool = []
  }

  /// Hears from the model again, and catches up on what changed while the view was away.
  private func reattachToModel() {
    guard isDetached else { return }
    isDetached = false
    model.view = self
    documentDidChange()
  }

  override func becomeFirstResponder() -> Bool {
    updateVisibleRows()
    return true
  }

  override func resignFirstResponder() -> Bool {
    DispatchQueue.main.async { [weak self] in self?.updateVisibleRows() }
    return true
  }

  // MARK: Hit-testing

  /// The row and side under a point, and the UTF-16 offset in that side's line.
  func position(at point: CGPoint, side fixedSide: DiffSide? = nil) -> (row: Int, side: DiffSide, offset: Int)? {
    guard let row = layout.row(at: point.y) else { return nil }
    // Unified, a change row has one side, and a context row's side is the number column under the point,
    // or the new side over its text.
    let documentRow = model.document.rows[row]
    let side =
      fixedSide
      ?? (columns.unified && documentRow.kind == .change ? unifiedSide(of: documentRow) : nil)
      ?? columns.side(at: point.x)
    var offset = 0
    if let source = drawnLine(row: model.document.rows[row], side: side),
      let line = typesetLine(TypesetCache.Key(blob: source.content.id, line: source.line, highlighted: source.highlight != nil))
    {
      let x = point.x - columns.text(side).minX - metrics.textInset + horizontalOffset
      if let wrap = wrap(row: documentRow, side: side) {
        // The visual line under the point, within the row.
        let visual = Int(max(0, point.y - layout.top(of: row)) / metrics.lineHeight)
        offset = line.offset(atX: x, visualLine: visual, wrap: wrap)
      } else {
        offset = line.offset(atX: x)
      }
    }
    return (row, side, offset)
  }

  func rowView(forRow index: Int) -> RowView? {
    rowViews[model.document.rows[index].id]
  }

  var tiledRowViews: Dictionary<RowID, RowView>.Values { rowViews.values }
  var tiledHeaderViews: Dictionary<RowID, FileHeaderView>.Values { headerViews.values }
}

// MARK: - Model changes

extension DiffDocumentView: DiffModelView {
  func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?) {
    heldPlace = nil
    replaceKeepingPlace(previousCursor: previousCursor, newRow: row)
  }

  func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?) {
    heldPlace = nil
    replaceKeepingPlace(previousCursor: previousCursor, anchorOnTop: true, newRow: row)
  }

  func modelDidChangeSearch() {
    updateVisibleRows()
    // VoiceOver hears where the search is when the current match changes.
    // A collapsed row that hides matches says so, and how to show them.
    if model.currentMatch != announcedMatch || model.currentHiddenRow != announcedHiddenRow {
      announcedMatch = model.currentMatch
      announcedHiddenRow = model.currentHiddenRow
      let announcement = model.currentMatch != nil ? model.searchStatus : model.hiddenStopAnnouncement
      if let announcement, let window {
        NSAccessibility.post(
          element: window, notification: .announcementRequested,
          userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
      }
    }
  }

  func modelDidLoadText(fileIndex: Int) {
    measureWidestLine(fileIndex)
    // The text decides where the file's lines wrap.
    rewrap(file: fileIndex)
    let file = model.document.files[fileIndex].rows
    updateRows { file.contains($0) }
    refreshHeader(forFile: fileIndex)
    accessibility.textDidLoad(fileIndex: fileIndex)
  }

  func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to newSelection: DiffSelection?) {
    var rows = IndexSet()
    for cursor in [from, to] { if let cursor { rows.insert(cursor.row) } }
    for selection in [selection, newSelection] {
      if let selection { rows.insert(integersIn: selection.rows.lowerBound..<(selection.rows.upperBound + 1)) }
    }
    updateRows { rows.contains($0) }
    if from != to {
      heldPlace = nil
      accessibility.cursorDidMove()
    }
  }

  /// Says at the line why it cannot take a comment, in a popover that closes on the next click or key, and
  /// to VoiceOver.
  func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide) {
    explanation?.close()
    guard window != nil, row < layout.rowCount else {
      NSSound.beep()
      return
    }
    let label = NSTextField(wrappingLabelWithString: reason)
    label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    label.preferredMaxLayoutWidth = 280
    label.setAccessibilityElement(false)
    let size = label.fittingSize
    let content = NSViewController()
    content.view = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 20, height: size.height + 16))
    label.frame = NSRect(x: 10, y: 8, width: size.width, height: size.height)
    content.view.addSubview(label)
    let popover = NSPopover()
    popover.contentViewController = content
    popover.behavior = .transient
    popover.animates = false
    let column = columns.side(side)
    let anchor = CGRect(
      x: column.minX + columns.markX, y: layout.top(of: row), width: columns.markWidth, height: layout.height(of: row))
    popover.show(relativeTo: anchor, of: self, preferredEdge: .maxY)
    explanation = popover
    if let window {
      NSAccessibility.post(
        element: window, notification: .announcementRequested,
        userInfo: [.announcement: reason, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
  }

  func modelRequestsReveal(_ reveal: DiffViewModel.Reveal) {
    heldPlace = nil
    scrollView?.reveal(reveal)
  }
}

// MARK: - Keys and the mouse

/// Keys and the mouse. See docs/ux.md, "Keyboard".
///
/// These overrides stay in this file. DiffViewer is a static framework, and the linker drops an object
/// file that nothing references, along with any Objective-C overrides declared in it.
///
/// Arrow keys arrive through the standard key bindings as `moveDown:` and friends, so a user's custom
/// bindings apply. Letters arrive as `insertText:`, where `j`, `k`, `h`, `l`, and `v` are the vim-style keys.
extension DiffDocumentView: NSMenuItemValidation {
  override func keyDown(with event: NSEvent) {
    interpretKeyEvents([event])
  }

  override func insertText(_ insertString: Any) {
    let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
    switch text {
    case "j": model.moveCursor(.down)
    case "k": model.moveCursor(.up)
    case "J": model.moveCursor(.down, extending: true)
    case "K": model.moveCursor(.up, extending: true)
    case "h": model.switchSide(to: .old)
    case "l": model.switchSide(to: .new)
    case "v": model.toggleLineRange()
    case "c": if !model.commentAtCursor() { NSSound.beep() }
    case "C": if !model.commentOnReview() { NSSound.beep() }
    case "/": if let searchRequested = model.searchRequested { searchRequested() } else { NSSound.beep() }
    case "n": if model.canStepThroughMatches { model.nextMatch() } else { NSSound.beep() }
    case "N": if model.canStepThroughMatches { model.previousMatch() } else { NSSound.beep() }
    case " ":
      if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { scrollPage(.up) } else { scrollPage(.down) }
    default: NSSound.beep()
    }
  }

  /// Return shows the hidden lines of the collapsed row under the cursor, or a collapsed generated file's
  /// diff.
  override func insertNewline(_ sender: Any?) {
    if model.expandAtCursor(.all) { return }
    if let cursor = model.cursor, model.isGeneratedNotice(cursor.row) {
      model.showGeneratedFile(row: cursor.row)
      return
    }
    NSSound.beep()
  }

  override func moveDown(_ sender: Any?) { model.moveCursor(.down) }
  override func moveUp(_ sender: Any?) { model.moveCursor(.up) }
  override func moveDownAndModifySelection(_ sender: Any?) { model.moveCursor(.down, extending: true) }
  override func moveUpAndModifySelection(_ sender: Any?) { model.moveCursor(.up, extending: true) }
  override func moveLeft(_ sender: Any?) { model.switchSide(to: .old) }
  override func moveRight(_ sender: Any?) { model.switchSide(to: .new) }
  override func moveLeftAndModifySelection(_ sender: Any?) { model.switchSide(to: .old) }
  override func moveRightAndModifySelection(_ sender: Any?) { model.switchSide(to: .new) }
  override func cancelOperation(_ sender: Any?) { model.cancelSelection() }
  override func pageDown(_ sender: Any?) { scrollPage(.down) }
  override func pageUp(_ sender: Any?) { scrollPage(.up) }
  override func scrollPageDown(_ sender: Any?) { scrollPage(.down) }
  override func scrollPageUp(_ sender: Any?) { scrollPage(.up) }
  override func scrollToBeginningOfDocument(_ sender: Any?) { scrollView?.scroll(toVisibleTop: 0, forCommand: false) }
  override func scrollToEndOfDocument(_ sender: Any?) { scrollView?.scroll(toVisibleTop: layout.height, forCommand: false) }
  override func moveToBeginningOfDocument(_ sender: Any?) { model.moveCursorToEnd(.up) }
  override func moveToEndOfDocument(_ sender: Any?) { model.moveCursorToEnd(.down) }

  private func scrollPage(_ direction: DiffNavigation.Direction) {
    guard let scrollView else { return }
    let page = max(metrics.lineHeight, scrollView.readingViewport.height - metrics.lineHeight * 2)
    let top = scrollView.visibleTop + (direction == .down ? page : -page)
    scrollView.scroll(toVisibleTop: top, forCommand: false)
  }

  // MARK: Mouse

  /// A click in an inactive window also places the cursor, so the reader does not click twice.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    let point = convert(event.locationInWindow, from: nil)
    guard let hit = position(at: point) else { return }
    let row = model.document.rows[hit.row]
    let hasLine = row.cell(on: hit.side) != nil
    // A click on a collapsed row shows its lines: all of them, or what the button under the pointer says.
    if row.kind == .collapsed, event.clickCount == 1, point.y < layout.bottom(of: hit.row),
      event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
    {
      model.expand(collapsedRow: hit.row, collapsedButton(at: point, row: hit.row) ?? .all, movingCursor: true)
      return
    }
    // A click on a collapsed generated file shows its diff, as its Show Diff button does.
    if model.isGeneratedNotice(hit.row), event.clickCount == 1, point.y < layout.bottom(of: hit.row),
      event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
    {
      model.showGeneratedFile(row: hit.row)
      return
    }
    // A click on an image file's row opens the image diff, as its Show Image button does.
    if model.isImageNotice(hit.row), event.clickCount == 1, point.y < layout.bottom(of: hit.row),
      event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
    {
      model.showImage(row: hit.row)
      return
    }
    // A click on a line number starts a comment on that line, or says why the line cannot take one (see
    // docs/ux.md, "Adding a comment").
    if hasLine, event.clickCount == 1,
      event.modifierFlags.intersection([.shift, .command, .option]).isEmpty,
      point.y < layout.bottom(of: hit.row), isInGutter(point, side: hit.side)
    {
      model.commentOnLine(row: hit.row, side: hit.side)
      return
    }
    if event.clickCount == 2, hasLine, let text = model.lineText(row, side: hit.side) {
      let word = NSAttributedString(string: text).doubleClick(at: min(hit.offset, max(0, (text as NSString).length - 1)))
      model.select(
        DiffSelection(
          side: hit.side, anchor: TextPosition(row: hit.row, offset: word.location),
          head: TextPosition(row: hit.row, offset: NSMaxRange(word)), granularity: .character))
      return
    }
    if event.clickCount >= 3, hasLine {
      model.select(.lines(side: hit.side, from: hit.row, to: hit.row))
      return
    }
    let anchor: TextPosition
    let side: DiffSide
    if event.modifierFlags.contains(.shift), let selection = model.selection, selection.granularity == .character {
      anchor = selection.anchor
      side = selection.side
      model.select(DiffSelection(side: side, anchor: anchor, head: head(at: point, side: side), granularity: .character))
    } else if event.modifierFlags.contains(.shift), let cursor = model.cursor {
      model.select(.lines(side: cursor.side, from: cursor.row, to: hit.row))
      return
    } else {
      anchor = TextPosition(row: hit.row, offset: hit.offset)
      side = hit.side
      model.click(row: hit.row, side: hit.side)
    }
    trackSelection(from: anchor, side: side, initial: event)
  }

  /// Follows a drag until the button is released, extending a character selection that stays on one side.
  /// Periodic events keep it scrolling while the pointer is held above or below the view.
  private func trackSelection(from anchor: TextPosition, side: DiffSide, initial: NSEvent) {
    guard let window else { return }
    // Refreshes wait until the button is released, because `anchor` is a row of the document on screen.
    model.mouseTrackingChanged(true)
    defer { model.mouseTrackingChanged(false) }
    NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
    defer { NSEvent.stopPeriodicEvents() }
    var last = initial
    while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
      if event.type == .leftMouseUp { break }
      if event.type == .leftMouseDragged { last = event }
      autoscroll(with: last)
      let point = convert(last.locationInWindow, from: nil)
      model.select(DiffSelection(side: side, anchor: anchor, head: head(at: point, side: side), granularity: .character))
    }
  }

  private func head(at point: CGPoint, side: DiffSide) -> TextPosition {
    let text = columns.text(side)
    // The selection stays on its side, wherever the pointer goes.
    let clamped = CGPoint(x: min(max(point.x, text.minX), text.maxX - 1), y: min(max(point.y, 0), max(0, layout.height - 1)))
    guard let hit = position(at: clamped, side: side) else { return TextPosition(row: 0, offset: 0) }
    return TextPosition(row: hit.row, offset: hit.offset)
  }

  // MARK: Hover

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  override func mouseMoved(with event: NSEvent) { updateGutterButton() }
  override func mouseExited(with event: NSEvent) { gutterButton.isHidden = true }

  @objc private func gutterButtonClicked() {
    guard let line = gutterButton.line, line.generation == model.document.generation else { return }
    window?.makeFirstResponder(self)
    model.commentOnLine(row: line.row, side: line.side)
  }

  // MARK: Copy

  @objc func copy(_ sender: Any?) {
    let model = model
    Task {
      guard let text = await model.selectedText() else {
        NSSound.beep()
        return
      }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
    }
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(copy(_:)): model.hasSelection
    default: true
    }
  }
}


extension String {
  fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

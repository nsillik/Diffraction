import Dependencies
import Foundation
import Git
import Highlighting
import Observation
import OSLog

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "diff-view")

/// What the diff view shows and where the reader is: the document, the text and colours loaded so far,
/// the cursor, and the selection. One per window.
///
/// Text arrives after the rows exist. The view reports which rows are on screen, and the model loads both
/// sides of the files nearest the viewport first, then highlights them. A row drawn before its text is
/// ready draws a placeholder, and redraws when the model says its file changed.
@MainActor
@Observable
public final class DiffViewModel {
  public private(set) var document: DiffDocument
  public let repository: Repository
  /// The file the reader is in, for the sidebar's selection: the file under the sticky header, or the file
  /// last chosen in the sidebar until the reader scrolls.
  public private(set) var currentFileIndex: Int?
  public private(set) var cursor: DiffCursor?
  public private(set) var selection: DiffSelection?
  /// Whether `v` started a line range that the cursor keys extend.
  public private(set) var isExtendingLines = false

  /// The view that shows this model. It is told about changes it must draw or scroll to.
  @ObservationIgnored weak var view: (any DiffModelView)?
  /// The rows on screen and not covered by the sticky header, as the view last reported them.
  @ObservationIgnored private(set) var visibleRows: Range<Int> = 0..<0
  @ObservationIgnored private(set) var changeStarts: [Int] = []
  @ObservationIgnored private var holdsFileSelection = false

  // MARK: Loaded text

  /// One side of one file: its text and colours as far as they have arrived.
  struct SideText {
    var content: FileContent?
    var highlight: HighlightedText?
    var failed = false
    /// Increases whenever the content or colours change, so the view knows to redraw.
    var version: UInt32 = 0
  }

  @ObservationIgnored private var sides: [SideText] = []
  @ObservationIgnored private var contents: [ObjectID: FileContent] = [:]
  @ObservationIgnored private var highlights: [HighlightKey: HighlightedText] = [:]
  @ObservationIgnored private var failedContent: Set<ObjectID> = []
  @ObservationIgnored private var attemptedHighlights: Set<HighlightKey> = []
  @ObservationIgnored private var sidesByBlob: [ObjectID: [SideIndex]] = [:]
  /// Sides near the viewport that need text, nearest first.
  @ObservationIgnored private var wanted: [SideIndex] = []
  @ObservationIgnored private var loading: [ObjectID: Task<Void, Never>] = [:]
  @ObservationIgnored private var highlightQueue: [HighlightRequest] = []
  @ObservationIgnored private var highlightTask: Task<Void, Never>?
  @ObservationIgnored private var priorityOfFile: [Int: Int] = [:]

  /// At most this many sides load at once, so a long scroll does not queue up the whole document.
  @ObservationIgnored var maximumConcurrentLoads = 4
  /// Files this many screens above and below the viewport load ahead of time.
  @ObservationIgnored var prefetchScreens = 2

  @ObservationIgnored @Dependency(\.diff) private var diffClient
  @ObservationIgnored @Dependency(\.highlighter) private var highlighter

  struct SideIndex: Hashable {
    var file: Int
    var side: DiffSide
    var slot: Int { file * 2 + (side == .old ? 0 : 1) }
  }

  public init(document: DiffDocument, repository: Repository) {
    self.document = document
    self.repository = repository
    prepare()
  }

  isolated deinit {
    for task in loading.values { task.cancel() }
    highlightTask?.cancel()
  }

  /// Shows a new document of the same comparison, such as after a reload. Loaded text and colours are
  /// kept, because they are keyed by blob id. The cursor stays if its row is still a stop.
  public func replaceDocument(_ document: DiffDocument) {
    self.document = document
    for task in loading.values { task.cancel() }
    loading = [:]
    highlightQueue = []
    prepare()
    if let cursor, !(cursor.row < document.rows.count && DiffNavigation.isStop(document.rows[cursor.row], side: cursor.side)) {
      self.cursor = nil
    }
    selection = nil
    isExtendingLines = false
    currentFileIndex = document.files.isEmpty ? nil : min(currentFileIndex ?? 0, document.files.count - 1)
    view?.modelDidReplaceDocument()
  }

  private func prepare() {
    changeStarts = DiffNavigation.changeStarts(in: document.rows)
    sides = Array(repeating: SideText(), count: document.files.count * 2)
    sidesByBlob = [:]
    for (fileIndex, file) in document.files.enumerated() {
      for side in DiffSide.allCases {
        guard let blob = needsText(file, side) else { continue }
        let index = SideIndex(file: fileIndex, side: side)
        sidesByBlob[blob, default: []].append(index)
        sides[index.slot].content = contents[blob]
        sides[index.slot].failed = failedContent.contains(blob)
        if let content = contents[blob] {
          sides[index.slot].highlight = highlights[highlightKey(content, path: file.side(side)?.path ?? "")]
        }
      }
    }
    if currentFileIndex == nil, !document.files.isEmpty { currentFileIndex = 0 }
  }

  /// The blob to load for a side, or nil when the side shows no text.
  private func needsText(_ file: DiffFile, _ side: DiffSide) -> ObjectID? {
    guard case let .text(hunks) = file.content, !hunks.isEmpty, let fileSide = file.side(side), fileSide.lineCount > 0
    else { return nil }
    return fileSide.blob
  }

  func text(file: Int, side: DiffSide) -> SideText {
    sides[SideIndex(file: file, side: side).slot]
  }

  /// The loaded text and colours of a blob, for typesetting its lines.
  func textSource(blob: ObjectID) -> (content: FileContent, highlight: HighlightedText?)? {
    for index in sidesByBlob[blob] ?? [] {
      if let content = sides[index.slot].content { return (content, sides[index.slot].highlight) }
    }
    return nil
  }

  /// A row's line on a side, or nil when its text is not loaded or the side is filler.
  func lineText(_ row: DiffRow, side: DiffSide) -> String? {
    guard let line = row.line(on: side), row.kind == .context || row.kind == .change,
      let content = sides[SideIndex(file: row.fileIndex, side: side).slot].content, line <= content.lineCount
    else { return nil }
    return content.line(line)
  }

  // MARK: Viewport

  /// Called by the view after it scrolls or resizes.
  ///
  /// `visibleRows` are the rows wholly on screen below the sticky header. `byUser` is false while the
  /// view scrolls for a command, so a file chosen in the sidebar stays selected even if it cannot reach
  /// the top of the viewport.
  func viewportChanged(visibleRows: Range<Int>, topFile: Int?, byUser: Bool) {
    self.visibleRows = visibleRows
    if byUser { holdsFileSelection = false }
    if !holdsFileSelection, let topFile, topFile != currentFileIndex { currentFileIndex = topFile }
    requestText(near: visibleRows)
  }

  /// Orders the files near the viewport by distance and starts loading the nearest.
  private func requestText(near visible: Range<Int>) {
    guard !document.rows.isEmpty, !visible.isEmpty else { return }
    let rows = document.rows
    let margin = visible.count * prefetchScreens
    let first = rows[visible.lowerBound].fileIndex
    let last = rows[visible.upperBound - 1].fileIndex
    let above = rows[max(0, visible.lowerBound - margin)].fileIndex
    let below = rows[min(rows.count - 1, visible.upperBound - 1 + margin)].fileIndex
    var order = Array(first...last)
    var up = first - 1
    var down = last + 1
    while up >= above || down <= below {
      if down <= below { order.append(down); down += 1 }
      if up >= above { order.append(up); up -= 1 }
    }
    priorityOfFile = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
    wanted = order.flatMap { file in
      DiffSide.allCases.map { SideIndex(file: file, side: $0) }
    }.filter { index in
      guard let blob = needsText(document.files[index.file], index.side) else { return false }
      return contents[blob] == nil && !failedContent.contains(blob)
    }
    startLoading()
  }

  private func startLoading() {
    var index = 0
    while loading.count < maximumConcurrentLoads, index < wanted.count {
      let side = wanted[index]
      index += 1
      guard let blob = needsText(document.files[side.file], side.side), contents[blob] == nil, loading[blob] == nil,
        !failedContent.contains(blob)
      else { continue }
      let request = ContentRequest(comparison: document.comparison, file: document.files[side.file], side: side.side)
      let repository = repository
      let client = diffClient
      loading[blob] = Task { [weak self] in
        let result: Result<FileContent, any Error>
        do {
          result = .success(try await Self.loadContent(client, repository, request))
        } catch {
          result = .failure(error)
        }
        guard !Task.isCancelled else { return }
        self?.contentArrived(blob, result, path: request.file.path)
      }
    }
  }

  private func contentArrived(_ blob: ObjectID, _ result: Result<FileContent, any Error>, path: String) {
    loading[blob] = nil
    switch result {
    case let .success(content):
      contents[blob] = content
      for index in sidesByBlob[blob] ?? [] {
        sides[index.slot].content = content
        sides[index.slot].version &+= 1
        queueHighlight(content, path: document.files[index.file].side(index.side)?.path ?? path, file: index.file)
        view?.modelDidLoadText(fileIndex: index.file)
      }
    case let .failure(error):
      logger.error("Could not load \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
      failedContent.insert(blob)
      for index in sidesByBlob[blob] ?? [] {
        sides[index.slot].failed = true
        sides[index.slot].version &+= 1
        view?.modelDidLoadText(fileIndex: index.file)
      }
    }
    wanted.removeAll { needsText(document.files[$0.file], $0.side) == blob }
    startLoading()
    startHighlighting()
  }

  private func highlightKey(_ content: FileContent, path: String) -> HighlightKey {
    let firstLine = content.lineCount > 0 ? content.line(1) : nil
    return HighlightKey(content: content.id, language: highlighter.language(path, firstLine))
  }

  private func queueHighlight(_ content: FileContent, path: String, file: Int) {
    let firstLine = content.lineCount > 0 ? content.line(1) : nil
    let request = HighlightRequest(content: content, language: highlighter.language(path, firstLine))
    if let highlight = highlights[request.key] {
      applyHighlight(highlight, key: request.key)
      return
    }
    guard !attemptedHighlights.contains(request.key), !highlightQueue.contains(where: { $0.key == request.key })
    else { return }
    highlightQueue.append(request)
  }

  /// Sends everything queued as one batch, nearest the viewport first. The next batch waits for this one.
  private func startHighlighting() {
    guard highlightTask == nil, !highlightQueue.isEmpty else { return }
    let rank = { (request: HighlightRequest) -> Int in
      let files = self.sidesByBlob[request.key.content]?.map(\.file) ?? []
      return files.compactMap { self.priorityOfFile[$0] }.min() ?? Int.max
    }
    let batch = highlightQueue.sorted { rank($0) < rank($1) }
    highlightQueue = []
    for request in batch { attemptedHighlights.insert(request.key) }
    let highlighter = highlighter
    highlightTask = Task { [weak self] in
      let stream = await Self.startHighlighting(highlighter, batch)
      for await result in stream {
        guard let self else { return }
        self.highlights[result.key] = result.text
        self.applyHighlight(result.text, key: result.key)
      }
      guard let self, !Task.isCancelled else { return }
      self.highlightTask = nil
      self.startHighlighting()
    }
  }

  private func applyHighlight(_ highlight: HighlightedText, key: HighlightKey) {
    for index in sidesByBlob[key.content] ?? [] {
      guard let content = sides[index.slot].content, sides[index.slot].highlight == nil,
        highlightKey(content, path: document.files[index.file].side(index.side)?.path ?? "") == key
      else { continue }
      sides[index.slot].highlight = highlight
      sides[index.slot].version &+= 1
      view?.modelDidLoadText(fileIndex: index.file)
    }
  }

  /// Loads the text a copy needs, wherever it is in the document.
  private func ensureText(files: Set<Int>, side: DiffSide) async {
    for file in files.sorted() {
      guard let blob = needsText(document.files[file], side), contents[blob] == nil, !failedContent.contains(blob)
      else { continue }
      if let task = loading[blob] {
        await task.value
        continue
      }
      let request = ContentRequest(comparison: document.comparison, file: document.files[file], side: side)
      let result: Result<FileContent, any Error>
      do {
        result = .success(try await Self.loadContent(diffClient, repository, request))
      } catch {
        result = .failure(error)
      }
      if contents[blob] == nil { contentArrived(blob, result, path: request.file.path) }
    }
  }

  /// Calls the clients off the main actor. With approachable concurrency, a client's async closure runs on
  /// its caller's actor, and a client may do its work when called, as the preview highlighter does.
  @concurrent
  nonisolated private static func loadContent(
    _ client: DiffClient, _ repository: Repository, _ request: ContentRequest
  ) async throws -> FileContent {
    try await client.content(repository, request)
  }

  @concurrent
  nonisolated private static func startHighlighting(
    _ highlighter: HighlightClient, _ batch: [HighlightRequest]
  ) async -> AsyncStream<HighlightResult> {
    highlighter.highlight(batch)
  }

  /// Waits until nothing is loading or highlighting. For tests and measurements.
  func settle() async {
    while true {
      if let task = loading.values.first {
        await task.value
      } else if let task = highlightTask {
        await task.value
      } else {
        return
      }
    }
  }

  // MARK: Cursor and selection

  /// Moves the cursor one stop down or up.
  ///
  /// If the cursor is off screen, it starts from the first or last stop on screen instead, so reading on
  /// after a scroll does not jump back. Extending, or a range started with `v`, selects whole lines from
  /// where the range started.
  func moveCursor(_ direction: DiffNavigation.Direction, extending: Bool = false) {
    let rows = document.rows
    guard !rows.isEmpty else { return }
    let side = cursor?.side ?? .new
    var target: DiffCursor?
    if let cursor, visibleRows.contains(cursor.row) || visibleRows.isEmpty {
      target = DiffNavigation.move(cursor, by: direction, in: rows)
    } else if !visibleRows.isEmpty {
      let row =
        switch direction {
        case .down: DiffNavigation.stop(atOrAfter: visibleRows.lowerBound, side: side, in: rows)
        case .up: DiffNavigation.stop(atOrBefore: visibleRows.upperBound - 1, side: side, in: rows)
        }
      target = row.map { DiffCursor(row: $0, side: side) }
    } else {
      target = DiffNavigation.stop(atOrAfter: 0, side: side, in: rows).map { DiffCursor(row: $0, side: side) }
    }
    guard let target else { return }
    let previous = cursor
    if extending || isExtendingLines {
      let anchor =
        if let selection, selection.granularity == .line, selection.side == target.side { selection.anchor.row } else {
          previous?.row ?? target.row
        }
      setCursor(target, selection: .lines(side: target.side, from: anchor, to: target.row), reveal: true)
    } else {
      setCursor(target, selection: nil, reveal: true)
    }
  }

  /// Moves the cursor to the first or last stop of the document.
  func moveCursorToEnd(_ direction: DiffNavigation.Direction) {
    let rows = document.rows
    let side = cursor?.side ?? .new
    let row =
      switch direction {
      case .up: DiffNavigation.stop(atOrAfter: 0, side: side, in: rows)
      case .down: DiffNavigation.stop(atOrBefore: rows.count - 1, side: side, in: rows)
      }
    guard let row else { return }
    isExtendingLines = false
    setCursor(DiffCursor(row: row, side: side), selection: nil, reveal: true)
  }

  /// Moves the cursor to the other side, as `h` and `l` or the left and right arrows do. A line range
  /// ends, because a range stays on one side.
  func switchSide(to side: DiffSide) {
    guard let cursor else {
      moveCursor(.down)
      return
    }
    guard let target = DiffNavigation.switchSide(cursor, to: side, in: document) else { return }
    isExtendingLines = false
    setCursor(target, selection: nil, reveal: true)
  }

  /// Starts a line range at the cursor, or ends the one in progress, as `v` does.
  func toggleLineRange() {
    if isExtendingLines {
      isExtendingLines = false
      return
    }
    guard let cursor else { return }
    isExtendingLines = true
    let selection =
      document.rows[cursor.row].cell(on: cursor.side) != nil
      ? DiffSelection.lines(side: cursor.side, from: cursor.row, to: cursor.row) : nil
    setCursor(cursor, selection: selection, reveal: true)
  }

  /// Ends a range and clears the selection, as Escape does.
  func cancelSelection() {
    isExtendingLines = false
    setCursor(cursor, selection: nil, reveal: false)
  }

  /// Puts the cursor on a row, as a click does. Rows that are not stops leave the cursor where it is.
  func click(row: Int, side: DiffSide) {
    isExtendingLines = false
    let target = DiffNavigation.isStop(document.rows[row], side: side) ? DiffCursor(row: row, side: side) : cursor
    setCursor(target, selection: nil, reveal: false)
  }

  /// Sets a selection made with the mouse. The cursor follows its moving end.
  func select(_ selection: DiffSelection?) {
    isExtendingLines = false
    var target = cursor
    if let selection, DiffNavigation.isStop(document.rows[selection.head.row], side: selection.side) {
      target = DiffCursor(row: selection.head.row, side: selection.side)
    }
    setCursor(target, selection: selection.flatMap { $0.isEmpty ? nil : $0 }, reveal: false)
  }

  private func setCursor(_ cursor: DiffCursor?, selection: DiffSelection?, reveal: Bool) {
    let oldCursor = self.cursor
    let oldSelection = self.selection
    if oldCursor != cursor { self.cursor = cursor }
    if oldSelection != selection { self.selection = selection }
    if oldCursor != cursor || oldSelection != selection {
      view?.modelDidMoveCursor(from: oldCursor, to: cursor, selection: oldSelection, to: selection)
    }
    if reveal, let cursor { view?.modelRequestsReveal(.row(cursor.row)) }
  }

  /// The selected text, or the selection's lines when nothing finer is selected. Loads any text the
  /// selection needs that is not loaded yet.
  public func selectedText() async -> String? {
    guard let selection else { return nil }
    if let text = selection.text(in: document.rows, line: lineText) { return text }
    let files = Set(selection.rows.filter { $0 < document.rows.count }.map { document.rows[$0].fileIndex })
    await ensureText(files: files, side: selection.side)
    return selection.text(in: document.rows, line: lineText)
  }

  public var hasSelection: Bool { selection.map { !$0.isEmpty } ?? false }

  // MARK: Navigation commands

  public var canGoToNextChange: Bool { target(change: .down) != nil }
  public var canGoToPreviousChange: Bool { target(change: .up) != nil }
  public var canGoToNextFile: Bool { target(file: .down) != nil }
  public var canGoToPreviousFile: Bool { target(file: .up) != nil }

  public func nextChange() { go(change: .down) }
  public func previousChange() { go(change: .up) }
  public func nextFile() { go(file: .down) }
  public func previousFile() { go(file: .up) }

  /// Where navigation starts: the cursor, or the top of the viewport when there is no cursor.
  private var origin: DiffCursor? {
    if let cursor { return cursor }
    guard !document.rows.isEmpty else { return nil }
    return DiffCursor(row: max(0, visibleRows.lowerBound - 1), side: .new)
  }

  private func target(change direction: DiffNavigation.Direction) -> DiffCursor? {
    guard let origin else { return nil }
    if cursor == nil, direction == .down, let first = changeStarts.first(where: { $0 >= visibleRows.lowerBound }) {
      return DiffNavigation.cursor(forChangeAt: first, preferring: .new, in: document.rows)
    }
    return DiffNavigation.change(from: origin, direction: direction, changeStarts: changeStarts, rows: document.rows)
  }

  private func target(file direction: DiffNavigation.Direction) -> (file: Int, cursor: DiffCursor?)? {
    guard let origin else { return nil }
    return DiffNavigation.file(from: origin, direction: direction, in: document)
  }

  private func go(change direction: DiffNavigation.Direction) {
    guard let target = target(change: direction) else { return }
    isExtendingLines = false
    setCursor(target, selection: nil, reveal: true)
  }

  private func go(file direction: DiffNavigation.Direction) {
    guard let target = target(file: direction) else { return }
    showFile(target.file, cursor: target.cursor)
  }

  /// Scrolls a file's header to the top and puts the cursor on its first stop, as choosing it in the
  /// sidebar does. The file stays selected even if it is too near the end to reach the top.
  public func fileSelected(_ fileIndex: Int) {
    guard document.files.indices.contains(fileIndex) else { return }
    showFile(fileIndex, cursor: DiffNavigation.firstStop(ofFile: fileIndex, preferring: cursor?.side ?? .new, in: document))
  }

  private func showFile(_ fileIndex: Int, cursor target: DiffCursor?) {
    isExtendingLines = false
    holdsFileSelection = true
    currentFileIndex = fileIndex
    setCursor(target ?? cursor, selection: nil, reveal: false)
    view?.modelRequestsReveal(.fileHeader(fileIndex))
  }

  /// Where the view should scroll.
  enum Reveal: Hashable {
    /// Scroll as little as possible to show a row.
    case row(Int)
    /// Put a file's header at the top.
    case fileHeader(Int)
  }
}

/// What the model tells its view.
@MainActor
protocol DiffModelView: AnyObject {
  func modelDidReplaceDocument()
  /// Text or colours arrived for one side or both sides of a file.
  func modelDidLoadText(fileIndex: Int)
  func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to: DiffSelection?)
  func modelRequestsReveal(_ reveal: DiffViewModel.Reveal)
}

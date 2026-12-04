import Dependencies
import Foundation
import Git
import Highlighting
import Observation
import OSLog
import Synchronization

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
  public private(set) var repository: Repository
  /// The file the reader is in, for the sidebar's selection and Comment on File: the cursor's file while the
  /// cursor is on screen, otherwise the file under a reading line a third of the way down the viewport, or
  /// the file last chosen in the sidebar until the reader scrolls (see docs/ux.md, "Keyboard").
  public private(set) var currentFileIndex: Int?
  public private(set) var cursor: DiffCursor?
  public private(set) var selection: DiffSelection?
  /// Whether `v` started a line range that the cursor keys extend.
  public internal(set) var isExtendingLines = false
  /// Views placed among the rows, such as comment threads, in the order they stack below a row.
  public internal(set) var attachments: [InlineAttachment] = []
  /// Whether the rows on screen stay where they are when the latest attachments went above the first file.
  @ObservationIgnored var attachmentsKeepPlace = false
  /// Makes the views for ``attachments``.
  @ObservationIgnored public weak var attachmentProvider: (any InlineAttachmentProvider)?
  /// Called when the reader asks to comment: `c`, a click on a line number, the gutter's `+`, or a file
  /// header's comment button.
  @ObservationIgnored public var commentRequested: ((CommentRequest) -> Void)?
  /// What the reader may comment on here (see docs/ux.md, "Adding a comment"). The review's diff takes
  /// comments anywhere; the changes since a round take them on the new side; a commit's diff takes none. Set
  /// it before the view appears.
  @ObservationIgnored public var commentPolicy = CommentPolicy.everything
  /// Whether the diff offers file and review comments, and each header's comment button.
  public var allowsComments: Bool {
    if case .nothing = commentPolicy { false } else { true }
  }
  /// Called after the document changes on screen without a change on disk: lines revealed, or the layout
  /// switched. The window asks its refresher again, after this document, so the next change is not mapped
  /// from the one before.
  @ObservationIgnored public var documentChangedOnScreen: (() -> Void)?

  // MARK: Search state (see DiffViewModel+Search.swift)

  /// The text searched for. Empty when there is no search.
  public internal(set) var searchQuery = ""
  /// Every match in the document on screen, in row order.
  public internal(set) var searchMatches: [SearchMatch] = []
  /// The match the reader is on, as an index into ``searchMatches``.
  public internal(set) var currentMatch: Int?
  /// Whether a search is running.
  public internal(set) var isSearching = false
  /// Whether the search stopped at ``DiffSearch/maximumMatches``.
  public internal(set) var searchIsTruncated = false
  /// How many matches each file has, by file index.
  public internal(set) var matchCountsByFile: [Int: Int] = [:]
  /// How many matches each collapsed row hides, by row.
  public internal(set) var hiddenMatches: [Int: Int] = [:]
  /// The collapsed row the reader stepped to with `n` or `N`, because it hides matches. Never set with
  /// ``currentMatch``.
  public internal(set) var currentHiddenRow: Int?
  /// Whether the lines collapsed rows hide are still being searched.
  public internal(set) var isCountingHidden = false
  /// Set when the reader shows the collapsed row they stepped to, so the first match it reveals becomes
  /// current.
  @ObservationIgnored var selectsMatchAfterReveal = false
  /// What the search in flight has yet to finish, so a document change mid-search searches it again.
  @ObservationIgnored var pendingSearch: SearchScope?
  /// Called when the reader asks to see a collapsed generated file's diff, with its path.
  @ObservationIgnored public var generatedFileShowRequested: ((String) -> Void)?
  /// Called when the reader asks to see an image file in the image diff, with its path.
  @ObservationIgnored public var imageShowRequested: ((String) -> Void)?
  /// Called when the reader presses `/` in the diff, to put the keys in the search field.
  @ObservationIgnored public var searchRequested: (() -> Void)?
  @ObservationIgnored var searchTask: Task<Void, Never>?
  /// The current match by file, side, line, and position, so it survives a refresh that moves its row.
  @ObservationIgnored var currentMatchKey: SearchMatchKey?

  /// The view that shows this model. It is told about changes it must draw or scroll to.
  @ObservationIgnored weak var view: (any DiffModelView)?
  /// The rows on screen and not covered by the sticky header, as the view last reported them.
  @ObservationIgnored private(set) var visibleRows: Range<Int> = 0..<0
  /// The file at the reading line, as the view last reported it.
  @ObservationIgnored private var readingFile: Int?
  @ObservationIgnored private(set) var changeStarts: [Int] = []
  @ObservationIgnored private var holdsFileSelection = false

  // MARK: Loaded text

  /// One side of one file: its text and colours as far as they have arrived.
  struct SideText {
    var content: FileContent?
    var highlight: HighlightedText?
    /// How the highlighter finished with ``content``: coloured, or uncoloured and why. Nil until it answers.
    var highlightOutcome: HighlightResult.Outcome?
    var failed = false
    /// The previous version's text, shown while this version's text loads or if it fails to load.
    var fallback: Fallback?
    /// Increases whenever the content or colours change, so the view knows to redraw.
    var version: UInt32 = 0
  }

  /// A previous version of a side, and which of its lines each current line came from.
  ///
  /// After a refresh, an edited file's new text loads asynchronously, and under a writer that never stops it
  /// can fail to rebuild because git read the file mid-write. Showing the previous version's lines until
  /// the new text arrives keeps the file readable instead of flashing placeholders or failures.
  struct Fallback {
    var content: FileContent
    var highlight: HighlightedText?
    /// For current line `n`, the previous line it came from at index `n - 1`, or 0 when it is new.
    var sources: [Int32]

    func line(forCurrent line: Int) -> Int? {
      guard line >= 1, line <= sources.count, sources[line - 1] > 0 else { return nil }
      return Int(sources[line - 1])
    }
  }

  @ObservationIgnored private var sides: [SideText] = []
  @ObservationIgnored private var contents: [ObjectID: FileContent] = [:]
  /// The highlighter's answers, by key, for blobs the document shows. An answer is final: a blob that timed
  /// out is not tried again (see docs/tech-stack.md, "Syntax highlighting").
  @ObservationIgnored private var highlights: [HighlightKey: HighlightResult] = [:]
  @ObservationIgnored private var failedContent: Set<ObjectID> = []
  @ObservationIgnored private var sidesByBlob: [ObjectID: [SideIndex]] = [:]
  /// Sides near the viewport that need text, nearest first.
  @ObservationIgnored private var wanted: [SideIndex] = []
  @ObservationIgnored private var loading: [ObjectID: Task<Void, Never>] = [:]
  /// Loaded sides waiting for the next batch. Rebuilt from every side without an answer when the document
  /// changes, so a refresh never drops one.
  @ObservationIgnored private var highlightQueue: [HighlightRequest] = []
  @ObservationIgnored private var highlightTask: Task<Void, Never>?
  /// The running batch's requests that have no answer yet.
  @ObservationIgnored private var highlightsInFlight: Set<HighlightKey> = []
  /// Counts batches, so a batch that was stopped cannot touch the state of the one after it.
  @ObservationIgnored private var highlightBatch = 0
  @ObservationIgnored private var priorityOfFile: [Int: Int] = [:]
  /// Word-level changes of each file's paired lines, by the file's two blobs (see ``WordChanges``).
  @ObservationIgnored private var wordChanges: [WordKey: WordChanges] = [:]
  @ObservationIgnored private var wordTasks: [WordKey: Task<Void, Never>] = [:]
  /// Fallback text by blob, so the view can typeset a fallback line by its blob as it does any other.
  @ObservationIgnored private var fallbackSources: [ObjectID: (content: FileContent, highlight: HighlightedText?)] = [:]
  /// Where the cursor was before a refresh moved it to another file, such as when a file is caught empty
  /// mid-write. A later refresh returns the cursor there if that line comes back and the reader has not
  /// moved it since.
  @ObservationIgnored private var displacedCursor: (path: String, side: DiffSide, line: Int, cursor: DiffCursor?, refreshesLeft: Int)?
  /// While the mouse is down, refreshes wait, so a drag's anchor keeps its row (see ``waitForMouseUp()``).
  @ObservationIgnored private(set) var isTrackingMouse = false
  @ObservationIgnored private var mouseUpWaiters: [CheckedContinuation<Void, Never>] = []

  /// At most this many sides load at once, so a long scroll does not queue up the whole document.
  @ObservationIgnored var maximumConcurrentLoads = 4
  /// Files this many screens above and below the viewport load ahead of time.
  @ObservationIgnored var prefetchScreens = 2

  @ObservationIgnored @Dependency(\.diff) private var diffClient
  @ObservationIgnored @Dependency(\.highlighter) private var highlighter
  @ObservationIgnored @Dependency(\.continuousClock) private var clock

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
    searchTask?.cancel()
    for task in loading.values { task.cancel() }
    for task in wordTasks.values { task.cancel() }
    highlightTask?.cancel()
  }

  /// Shows a new document of the same comparison, such as after a reload.
  ///
  /// The cursor and the selection stay on the same file and line, and the view keeps the reader's row at
  /// the same height on screen. Loaded text and colours are kept for the blobs the new document still uses,
  /// and released for the rest.
  /// Shows a new document whose content reads from another repository value, such as the changes since a
  /// round, whose scratch object folder changes with each comparison. The repository is the same one.
  public func replaceDocument(_ document: DiffDocument, repository: Repository) {
    precondition(repository.topLevel == self.repository.topLevel, "A diff stays on one repository")
    self.repository = repository
    replaceDocument(document)
  }

  public func replaceDocument(_ document: DiffDocument) {
    let previous = self.document
    // A reload has no line maps, so lines the reader revealed are carried by path and line number.
    let document = document.carryingRevealedLines(from: previous).laidOut(previous.layout).document
    let previousCursor = cursor
    let locator = LineLocator(previous: previous, current: document)
    let newCursor = cursor.flatMap { carry($0, locator: locator) }
    let newSelection = selection.flatMap { carry($0, locator: locator) }
    let newFile = currentFileIndex.flatMap { locator.file(previous: $0) }
    swapDocument(document)
    cursor = newCursor
    selection = newSelection
    if newSelection?.granularity != .line { isExtendingLines = false }
    currentFileIndex = newFile ?? (document.files.isEmpty ? nil : min(currentFileIndex ?? 0, document.files.count - 1))
    view?.modelDidReplaceDocument(previousCursor: previousCursor) { locator.row(previous: $0, side: previousCursor?.side ?? .new) }
  }

  /// Where a cursor goes in a replacement document: the row showing the same line of the same file, moved
  /// to a stop on its side. Nil when its file left the diff.
  private func carry(_ cursor: DiffCursor, locator: LineLocator) -> DiffCursor? {
    guard let row = locator.row(previous: cursor.row, side: cursor.side) else { return nil }
    let rows = locator.current.rows
    let unified = locator.current.layout == .unified
    if let stop = DiffNavigation.stop(atOrAfter: row, side: cursor.side, in: rows, unified: unified),
      rows[stop].fileIndex == rows[row].fileIndex
    {
      return DiffNavigation.normalized(DiffCursor(row: stop, side: cursor.side), in: rows, unified: unified)
    }
    return DiffNavigation.stop(atOrBefore: row, side: cursor.side, in: rows, unified: unified).map {
      DiffNavigation.normalized(DiffCursor(row: $0, side: cursor.side), in: rows, unified: unified)
    }
  }

  /// Where a selection goes in a replacement document: each end to the same file and line. Nil when
  /// either end's file left the diff.
  private func carry(_ selection: DiffSelection, locator: LineLocator) -> DiffSelection? {
    guard let anchor = locator.row(previous: selection.anchor.row, side: selection.side),
      let head = locator.row(previous: selection.head.row, side: selection.side)
    else { return nil }
    var carried = selection
    carried.anchor.row = anchor
    carried.head.row = head
    return carried.isEmpty ? nil : carried
  }

  /// Makes `document` current: stops loads for the old one, releases text and colours no file uses any
  /// more, and rebuilds the per-file state from what is kept.
  private func swapDocument(_ document: DiffDocument, fallbacks: [SideIndex: Fallback] = [:]) {
    let previous = self.document
    self.document = document
    let used = usedBlobs()
    // Loads for blobs the new document still shows keep going; the rest stop.
    for (blob, task) in loading where !used.contains(blob) {
      task.cancel()
      loading[blob] = nil
    }
    // These name files by index in the old document, so they would load the wrong files now.
    wanted = []
    // Highlighting starts before the view reports the new viewport, so the files near it keep their places by
    // path, and the batch the swap starts colours them first.
    var rankOfPath: [String: Int] = [:]
    for (index, rank) in priorityOfFile where previous.files.indices.contains(index) {
      rankOfPath[previous.files[index].path] = min(rank, rankOfPath[previous.files[index].path] ?? .max)
    }
    priorityOfFile = [:]
    for (index, file) in document.files.enumerated() {
      if let rank = rankOfPath[file.path] { priorityOfFile[index] = rank }
    }
    pruneCaches(keeping: used)
    stopStaleHighlighting(keeping: used)
    prepare(fallbacks: fallbacks)
    // Before the view draws the new document, so no match is drawn on another row.
    searchDocumentChanged(from: previous)
  }

  private func usedBlobs() -> Set<ObjectID> {
    var used = Set<ObjectID>()
    for file in document.files {
      for side in DiffSide.allCases { if let blob = needsText(file, side) { used.insert(blob) } }
    }
    return used
  }

  /// Keeps only the text and colours of blobs the current document shows, so a long session of reloads
  /// and refreshes does not hold every version of every edited file.
  private func pruneCaches(keeping used: Set<ObjectID>) {
    contents = contents.filter { used.contains($0.key) }
    highlights = highlights.filter { used.contains($0.key.content) }
    failedContent.formIntersection(used)
    wordChanges = wordChanges.filter { used.contains($0.key.old) && used.contains($0.key.new) }
    for (key, task) in wordTasks where !used.contains(key.old) || !used.contains(key.new) {
      task.cancel()
      wordTasks[key] = nil
    }
  }

  /// The injected clock, for the search's pause.
  var searchClock: any Clock<Duration> { clock }

  /// The text loaded so far, by blob, for a search to start from.
  var loadedContents: [ObjectID: FileContent] { contents }

  /// Loads any side of a document's file off the main actor, for a search.
  func searchLoader() -> @Sendable (DiffFile, DiffSide) async -> FileContent? {
    let client = diffClient
    let repository = repository
    let comparison = document.comparison
    return { file, side in
      try? await Self.loadContent(client, repository, ContentRequest(comparison: comparison, file: file, side: side))
    }
  }

  /// The number of blobs whose text and colours are held, for tests.
  var cachedBlobCount: (contents: Int, highlights: Int) { (contents.count, highlights.count) }

  private func prepare(fallbacks: [SideIndex: Fallback] = [:]) {
    changeStarts = DiffNavigation.changeStarts(in: document.rows)
    sides = Array(repeating: SideText(), count: document.files.count * 2)
    sidesByBlob = [:]
    fallbackSources = [:]
    for (fileIndex, file) in document.files.enumerated() {
      for side in DiffSide.allCases {
        guard let blob = needsText(file, side) else { continue }
        let index = SideIndex(file: fileIndex, side: side)
        sidesByBlob[blob, default: []].append(index)
        sides[index.slot].content = contents[blob]
        sides[index.slot].failed = failedContent.contains(blob)
        if let content = contents[blob] {
          let result = highlights[highlightKey(content, path: file.side(side)?.path ?? "")]
          sides[index.slot].highlight = result?.text
          sides[index.slot].highlightOutcome = result?.outcome
        } else if let fallback = fallbacks[index] {
          sides[index.slot].fallback = fallback
          fallbackSources[fallback.content.id] = (fallback.content, fallback.highlight)
        }
      }
    }
    if currentFileIndex == nil, !document.files.isEmpty { currentFileIndex = 0 }
    for fileIndex in document.files.indices { requestWordChanges(fileIndex: fileIndex) }
    queueUnansweredHighlights()
  }

  /// Queues every side whose text is loaded and has no answer from the highlighter, and starts a batch.
  ///
  /// A side's text loads once, so the request made when it arrived is the only one. If a refresh replaced
  /// the queue before that request ran, nothing would ask again and the side would stay uncoloured (#49).
  private func queueUnansweredHighlights() {
    highlightQueue = []
    for (fileIndex, file) in document.files.enumerated() {
      for side in DiffSide.allCases {
        let text = sides[SideIndex(file: fileIndex, side: side).slot]
        guard let content = text.content, text.highlightOutcome == nil else { continue }
        queueHighlight(content, path: file.side(side)?.path ?? "")
      }
    }
    startHighlighting()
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
    return fallbackSources[blob]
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
  /// `visibleRows` are the rows wholly on screen below the sticky header, and `readingFile` is the file at
  /// the reading line, a third of the way down them. `byUser` is false while the view scrolls for a
  /// command, so a file chosen in the sidebar stays selected even if it cannot reach the top of the viewport.
  func viewportChanged(visibleRows: Range<Int>, readingFile: Int?, byUser: Bool) {
    self.visibleRows = visibleRows
    self.readingFile = readingFile
    if byUser { holdsFileSelection = false }
    updateCurrentFile()
    requestText(near: visibleRows)
  }

  /// How far down the reading viewport the reading line is, which picks the current file when the cursor
  /// is off screen. A file barely on screen at the top no longer counts as the one being read.
  static let readingLine: CGFloat = 1.0 / 3

  /// The cursor's file if the cursor is on screen, otherwise the reading line's, unless the sidebar's
  /// choice holds.
  private func updateCurrentFile() {
    guard !holdsFileSelection else { return }
    let file: Int?
    if let cursor, visibleRows.contains(cursor.row), document.rows.indices.contains(cursor.row) {
      file = document.rows[cursor.row].fileIndex
    } else {
      file = readingFile
    }
    if let file, file != currentFileIndex, document.files.indices.contains(file) { currentFileIndex = file }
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
        sides[index.slot].fallback = nil
        sides[index.slot].version &+= 1
        queueHighlight(content, path: document.files[index.file].side(index.side)?.path ?? path)
        view?.modelDidLoadText(fileIndex: index.file)
        requestWordChanges(fileIndex: index.file)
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

  private func queueHighlight(_ content: FileContent, path: String) {
    let firstLine = content.lineCount > 0 ? content.line(1) : nil
    let request = HighlightRequest(content: content, language: highlighter.language(path, firstLine))
    if let result = highlights[request.key] {
      applyHighlight(result)
      return
    }
    guard !highlightsInFlight.contains(request.key), !highlightQueue.contains(where: { $0.key == request.key })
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
    highlightsInFlight = Set(batch.map(\.key))
    highlightBatch &+= 1
    let id = highlightBatch
    let highlighter = highlighter
    highlightTask = Task { [weak self] in
      let stream = await Self.startHighlighting(highlighter, batch)
      for await result in stream {
        guard let self, self.highlightBatch == id else { return }
        self.highlightArrived(result)
      }
      self?.highlightBatchEnded(id)
    }
  }

  private func highlightArrived(_ result: HighlightResult) {
    highlightsInFlight.remove(result.key)
    // A refresh can leave a batch running for text no file shows any more. Its answers are not kept, so
    // the cache holds only what the document shows.
    guard sidesByBlob[result.key.content] != nil else { return }
    highlights[result.key] = result
    applyHighlight(result)
  }

  /// Clears the finished batch and starts the next. A stopped batch was already cleared when it was
  /// stopped, so a later batch may be running.
  private func highlightBatchEnded(_ id: Int) {
    guard id == highlightBatch else { return }
    highlightTask = nil
    if !highlightsInFlight.isEmpty {
      // The client promises one answer per request. Without one, the side is asked for again by the next
      // document, rather than retried at once, so a client that never answers cannot loop.
      reportIssue("The highlighter finished a batch without answering \(highlightsInFlight.count) of its requests")
      highlightsInFlight = []
    }
    startHighlighting()
  }

  /// Stops the running batch when every request it has not answered is for text the document no longer
  /// shows, such as an older version of a file an agent is editing. The new version then does not wait
  /// for colours nobody will see. A batch with any request still shown keeps running, so a stream of
  /// refreshes cannot starve it.
  private func stopStaleHighlighting(keeping used: Set<ObjectID>) {
    guard let task = highlightTask, !highlightsInFlight.isEmpty,
      !highlightsInFlight.contains(where: { used.contains($0.content) })
    else { return }
    task.cancel()
    highlightTask = nil
    highlightsInFlight = []
    highlightBatch &+= 1
  }

  private func applyHighlight(_ result: HighlightResult) {
    let key = result.key
    for index in sidesByBlob[key.content] ?? [] {
      guard let content = sides[index.slot].content, sides[index.slot].highlightOutcome == nil,
        highlightKey(content, path: document.files[index.file].side(index.side)?.path ?? "") == key
      else { continue }
      sides[index.slot].highlight = result.text
      sides[index.slot].highlightOutcome = result.outcome
      sides[index.slot].version &+= 1
      view?.modelDidLoadText(fileIndex: index.file)
    }
  }

  /// Where each file's text and colours are, one line per file, such as "a.swift: old highlighted, new
  /// loading". Files far from the viewport are not loaded until the reader nears them. For the development
  /// driver.
  public var textStateDescription: [String] {
    document.files.enumerated().map { fileIndex, file in
      let states = DiffSide.allCases.compactMap { side -> String? in
        guard let blob = needsText(file, side) else { return nil }
        let text = sides[SideIndex(file: fileIndex, side: side).slot]
        let previous = text.fallback == nil ? "" : ", previous version shown"
        let state =
          switch (text.content, text.failed, text.highlightOutcome) {
          case (nil, true, _): "failed to load"
          case (nil, false, _): (loading[blob] == nil ? "not loaded" : "loading") + previous
          case (_, _, nil): "colours pending"
          case (_, _, .highlighted?): "highlighted"
          case (_, _, .unsupportedLanguage?): "uncoloured, no grammar"
          case (_, _, .timedOut?): "uncoloured, timed out"
          }
        return "\(side) \(state)"
      }
      return "\(file.path): \(states.isEmpty ? "no text" : states.joined(separator: ", "))"
    }
  }

  /// The sides of a file the highlighter gave up on because they took too long, for its header.
  func sidesTooSlowToHighlight(file: Int) -> [DiffSide] {
    guard document.files.indices.contains(file) else { return [] }
    return DiffSide.allCases.filter { sides[SideIndex(file: file, side: $0).slot].highlightOutcome == .timedOut }
  }

  /// One side of a file as a given document showed it, even after the window has moved on to a newer one.
  /// A working-tree side is rebuilt from that document's base and patch, so a later edit does not leak in.
  public func content(of file: DiffFile, side: DiffSide, in document: DiffDocument) async -> FileContent? {
    if let blob = file.side(side)?.blob, let loaded = textSource(blob: blob)?.content { return loaded }
    let request = ContentRequest(comparison: document.comparison, file: file, side: side)
    return try? await Self.loadContent(diffClient, repository, request)
  }

  /// Reads the document's text without loading it into the model, for work that reads every file, such as
  /// rule 5 of re-anchoring. Text already loaded for `files` is used as it is. See ``DiffTextReader``.
  public func textReader(files: some Sequence<Int>) -> DiffTextReader {
    var loaded: [ObjectID: FileContent] = [:]
    for file in files where document.files.indices.contains(file) {
      for side in DiffSide.allCases {
        if let blob = document.files[file].side(side)?.blob, let content = contents[blob] { loaded[blob] = content }
      }
    }
    return DiffTextReader(client: diffClient, repository: repository, comparison: document.comparison, loaded: loaded)
  }


  /// Loads the text a copy needs, wherever it is in the document.
  func ensureText(files: Set<Int>, side: DiffSide) async {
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
  nonisolated static func loadContent(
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

  /// Waits until nothing is loading, highlighting, or comparing words. For tests and measurements.
  func settle() async {
    while true {
      if let task = loading.values.first {
        await task.value
      } else if let task = highlightTask {
        await task.value
      } else if let task = wordTasks.values.first {
        await task.value
      } else {
        return
      }
    }
  }

  /// Whether the document is laid out unified: one column, removed lines above added ones.
  public var isUnified: Bool { document.layout == .unified }

  // MARK: Word changes

  /// Which words changed in one file's paired lines: a removed line and the added line beside it. Keyed by
  /// line number on each side; lines without word highlights are missing.
  struct WordChanges: Sendable {
    var old: [Int: [Range<Int>]] = [:]
    var new: [Int: [Range<Int>]] = [:]
  }

  /// A file's two versions decide its hunks, and so which lines are paired, as does whitespace.
  struct WordKey: Hashable {
    var old: ObjectID
    var new: ObjectID
    var ignoresWhitespace: Bool
  }

  private func wordKey(_ fileIndex: Int) -> WordKey? {
    let file = document.files[fileIndex]
    guard let old = needsText(file, .old), let new = needsText(file, .new) else { return nil }
    return WordKey(old: old, new: new, ignoresWhitespace: document.ignoresWhitespace)
  }

  /// Compares a file's paired lines off the main actor, once both sides' text is loaded.
  private func requestWordChanges(fileIndex: Int) {
    guard let key = wordKey(fileIndex), wordChanges[key] == nil, wordTasks[key] == nil,
      let old = contents[key.old], let new = contents[key.new]
    else { return }
    let pairs = document.pairedLines(file: fileIndex).map { WordPair(old: $0.old, new: $0.new) }
    guard !pairs.isEmpty else {
      wordChanges[key] = WordChanges()
      return
    }
    wordTasks[key] = Task { [weak self] in
      let changes = await Self.compareWords(old, new, pairs, ignoringWhitespace: key.ignoresWhitespace)
      guard !Task.isCancelled, let self else { return }
      self.wordTasks[key] = nil
      self.wordChanges[key] = changes
      for index in self.sidesByBlob[key.new] ?? [] where index.side == .new && self.wordKey(index.file) == key {
        self.view?.modelDidLoadText(fileIndex: index.file)
      }
    }
  }

  struct WordPair: Sendable {
    var old: Int
    var new: Int
  }

  @concurrent
  nonisolated private static func compareWords(
    _ old: FileContent, _ new: FileContent, _ pairs: [WordPair], ignoringWhitespace: Bool
  ) async -> WordChanges {
    var changes = WordChanges()
    // A UTF-8 line has at least as many bytes as UTF-16 units, and at most three bytes per unit.
    let byteLimit = WordDiff.maximumLineLength * 3
    for (index, pair) in pairs.enumerated() {
      // Long files take turns with other work on the cooperative pool, and stop when cancelled.
      if index % 256 == 255 { await Task.yield() }
      if Task.isCancelled { break }
      guard pair.old <= old.lineCount, pair.new <= new.lineCount,
        old.lineBytes(pair.old).count <= byteLimit, new.lineBytes(pair.new).count <= byteLimit,
        let found = WordDiff.changes(old: old.line(pair.old), new: new.line(pair.new), ignoringWhitespace: ignoringWhitespace)
      else { continue }
      if !found.old.isEmpty { changes.old[pair.old] = found.old }
      if !found.new.isEmpty { changes.new[pair.new] = found.new }
    }
    return changes
  }

  /// The words that changed on one side of a change row, as UTF-16 ranges of its line. Empty until the
  /// file's pairs are compared, and for lines without a partner.
  func wordChanges(_ row: DiffRow, side: DiffSide) -> [Range<Int>] {
    guard row.kind == .change, let line = row.line(on: side), let key = wordKey(row.fileIndex),
      let changes = wordChanges[key]
    else { return [] }
    return (side == .old ? changes.old[line] : changes.new[line]) ?? []
  }

  // MARK: Live refresh

  /// Shows a document that differs from the one on screen only in the unchanged lines it reveals.
  ///
  /// The files are the same, so loaded text and colours stay. `rowMap` gives each previous row's new row;
  /// the cursor and selection follow it, and the view keeps the top of the viewport where it was.
  func showRevealedLines(
    _ revealed: DiffDocument, cursor newCursor: DiffCursor?, rowMap: @escaping (Int) -> Int?, revealCursor: Bool
  ) {
    let previousCursor = cursor
    let newSelection = selection.flatMap { selection -> DiffSelection? in
      guard let anchor = rowMap(selection.anchor.row), let head = rowMap(selection.head.row) else { return nil }
      var moved = selection
      moved.anchor.row = anchor
      moved.head.row = head
      return moved
    }
    let previous = document
    document = revealed
    changeStarts = DiffNavigation.changeStarts(in: document.rows)
    cursor = newCursor
    selection = newSelection
    if newSelection == nil { isExtendingLines = false }
    searchDocumentChanged(from: previous)
    view?.modelDidRevealLines(previousCursor: previousCursor, row: rowMap)
    if revealCursor, let newCursor { view?.modelRequestsReveal(.row(newCursor.row)) }
    documentChangedOnScreen?()
  }

  /// Shows the document side by side or unified (see docs/ux.md, "Layouts").
  ///
  /// The files are the same, so loaded text and colours stay. The cursor and the selection keep their
  /// lines and sides, and the view keeps the cursor's line where it was on screen, or else the top row.
  public func setLayout(_ layout: DiffDocument.Layout) {
    guard layout != document.layout else { return }
    let previousCursor = cursor
    var (laidOut, map) = document.laidOut(layout)
    laidOut.generation = document.generation + 1
    let unified = layout == .unified
    let newCursor = cursor.flatMap { cursor in
      map.row(cursor.row, side: cursor.side).map {
        DiffNavigation.normalized(DiffCursor(row: $0, side: cursor.side), in: laidOut.rows, unified: unified)
      }
    }
    let newSelection = selection.flatMap { selection -> DiffSelection? in
      guard let anchor = map.row(selection.anchor.row, side: selection.side),
        let head = map.row(selection.head.row, side: selection.side)
      else { return nil }
      var moved = selection
      moved.anchor.row = anchor
      moved.head.row = head
      return moved.isEmpty ? nil : moved
    }
    let previous = document
    document = laidOut
    changeStarts = DiffNavigation.changeStarts(in: document.rows)
    displacedCursor = nil
    cursor = newCursor
    selection = newSelection
    if newSelection == nil { isExtendingLines = false }
    searchDocumentChanged(from: previous)
    let side = previousCursor?.side ?? .new
    view?.modelDidReplaceDocument(previousCursor: previousCursor) { map.row($0, side: side) }
    documentChangedOnScreen?()
  }

  /// Applies a live refresh, keeping the reader's place (see docs/ux.md, "Live updates").
  ///
  /// The update is refused, and false returned, unless its mapping starts from the document on screen.
  /// The cursor and the selection follow their lines through the mapping. When the cursor's line is gone,
  /// the next surviving row takes its place. A selection whose lines are all gone is cleared. The view
  /// keeps the anchor row at the same height on screen and redraws only rows that changed.
  /// A reload without a mapping uses ``replaceDocument(_:)`` instead.
  @discardableResult
  public func apply(_ update: DocumentUpdate) -> Bool {
    let mapping = update.mapping
    guard mapping.fromGeneration == document.generation, mapping.toGeneration == update.document.generation,
      mapping.fates.count == document.rows.count
    else { return false }
    let previous = document
    let previousCursor = cursor
    let current = update.document
    var newCursor = cursor.flatMap { carry($0, mapping: mapping, from: previous, to: current) }
    let newSelection = selection.flatMap { carry($0, mapping: mapping, from: previous, to: current) }
    let newFile = currentFileIndex.flatMap { index -> Int? in
      guard previous.files.indices.contains(index) else { return nil }
      return (mapping.newLinks.indices.contains(index) ? mapping.newLinks[index]?.file : nil)
        ?? (mapping.oldLinks.indices.contains(index) ? mapping.oldLinks[index]?.file : nil)
    }
    let fallbacks = fallbacks(for: mapping, from: previous, to: current)
    newCursor = followDisplacedCursor(newCursor, from: previousCursor, previous: previous, current: current)

    swapDocument(current, fallbacks: fallbacks)
    cursor = newCursor
    if let displaced = displacedCursor { displacedCursor?.cursor = newCursor ?? displaced.cursor }
    selection = newSelection
    if newSelection?.granularity != .line { isExtendingLines = false }
    if let newFile { currentFileIndex = newFile } else if let currentFileIndex, currentFileIndex >= current.files.count {
      self.currentFileIndex = current.files.isEmpty ? nil : current.files.count - 1
    }
    // The view keeps the reader's place through the mapping: a row that survives keeps its place, and a
    // row that is gone hands it to the next surviving row.
    let fates = mapping.fates
    view?.modelDidReplaceDocument(previousCursor: previousCursor) { row in
      guard fates.indices.contains(row) else { return nil }
      switch fates[row] {
      case let .same(new), let .changed(new): return new
      case let .gone(before, after): return after ?? before
      }
    }
    return true
  }

  /// Where a cursor goes in the next document: the row showing the same line on its side, or the nearest
  /// surviving row, moved to a stop on its side.
  private func carry(_ cursor: DiffCursor, mapping: RowMapping, from previous: DiffDocument, to current: DiffDocument)
    -> DiffCursor?
  {
    guard !current.rows.isEmpty else { return nil }
    let row = mapping.row(forPreviousRow: cursor.row, side: cursor.side, in: previous, current: current) ?? 0
    let rows = current.rows
    let unified = current.layout == .unified
    if let stop = DiffNavigation.stop(atOrAfter: row, side: cursor.side, in: rows, unified: unified) {
      return DiffNavigation.normalized(DiffCursor(row: stop, side: cursor.side), in: rows, unified: unified)
    }
    if let stop = DiffNavigation.stop(atOrBefore: row, side: cursor.side, in: rows, unified: unified) {
      return DiffNavigation.normalized(DiffCursor(row: stop, side: cursor.side), in: rows, unified: unified)
    }
    return DiffNavigation.firstStop(ofFile: rows[min(row, rows.count - 1)].fileIndex, preferring: cursor.side, in: current)
  }

  /// Remembers the cursor's file and line when a refresh moves it to another file, and returns it there
  /// when a later refresh shows that line again.
  ///
  /// A file caught empty or missing mid-write loses every row, so the cursor moves to the next file. The
  /// file usually comes back on the next refresh. The cursor returns for up to ``displacementRefreshes``
  /// refreshes, unless the reader moves it first.
  private func followDisplacedCursor(
    _ carried: DiffCursor?, from previousCursor: DiffCursor?, previous: DiffDocument, current: DiffDocument
  ) -> DiffCursor? {
    if let displaced = displacedCursor {
      // The reader moved the cursor since, so it stays where they put it.
      guard displaced.cursor == previousCursor else {
        displacedCursor = nil
        return carried
      }
      if let file = current.files.firstIndex(where: { $0.path == displaced.path }),
        let row = current.rowIndex(fileIndex: file, side: displaced.side, line: displaced.line),
        DiffNavigation.isStop(current.rows[row], side: displaced.side, unified: current.layout == .unified)
      {
        displacedCursor = nil
        return DiffCursor(row: row, side: displaced.side)
      }
      displacedCursor?.refreshesLeft -= 1
      if (displacedCursor?.refreshesLeft ?? 0) <= 0 { displacedCursor = nil }
      return carried
    }
    guard let previousCursor, let carried, previous.rows.indices.contains(previousCursor.row) else { return carried }
    let row = previous.rows[previousCursor.row]
    let path = previous.files[row.fileIndex].path
    guard current.files[current.rows[carried.row].fileIndex].path != path,
      let line = row.line(on: previousCursor.side)
    else { return carried }
    displacedCursor = (path, previousCursor.side, line, carried, Self.displacementRefreshes)
    return carried
  }

  /// How many refreshes a displaced cursor waits for its line to come back.
  static let displacementRefreshes = 20

  /// Where a selection goes in the next document, shrinking to the part that survives.
  ///
  /// An end whose line survives follows it. A gone first end moves to the next surviving row, and a gone
  /// last end to the previous one, so the selection never grows to lines the reader did not select. If
  /// none of its lines survives, the selection is cleared.
  private func carry(
    _ selection: DiffSelection, mapping: RowMapping, from previous: DiffDocument, to current: DiffDocument
  ) -> DiffSelection? {
    let survives = selection.rows.contains { index in
      index < previous.rows.count && previous.rows[index].cell(on: selection.side) != nil
        && mapping.fates[index].row != nil
    }
    guard survives else { return nil }
    func carryEnd(_ position: TextPosition, isFirst: Bool) -> TextPosition? {
      guard mapping.fates.indices.contains(position.row) else { return nil }
      if case let .gone(before, after) = mapping.fates[position.row] {
        // A whole line is gone, so the end covers the whole surviving neighbour.
        return (isFirst ? after : before).map { TextPosition(row: $0, offset: isFirst ? 0 : Int.max) }
      }
      return mapping.row(forPreviousRow: position.row, side: selection.side, in: previous, current: current)
        .map { TextPosition(row: $0, offset: position.offset) }
    }
    let anchorIsFirst = selection.anchor <= selection.head
    guard let anchor = carryEnd(selection.anchor, isFirst: anchorIsFirst),
      let head = carryEnd(selection.head, isFirst: !anchorIsFirst)
    else { return nil }
    let first = anchorIsFirst ? anchor : head
    let last = anchorIsFirst ? head : anchor
    guard first.row <= last.row else { return nil }
    var carried = selection
    carried.anchor = anchor
    carried.head = head
    return carried.isEmpty ? nil : carried
  }

  /// The previous version's text for each side of the next document whose own text is not loaded yet.
  ///
  /// A side's previous version is found through the mapping's file links, and its lines through the
  /// link's line map. If the previous side was itself showing a fallback, the line maps chain.
  private func fallbacks(for mapping: RowMapping, from previous: DiffDocument, to current: DiffDocument)
    -> [SideIndex: Fallback]
  {
    var fallbacks: [SideIndex: Fallback] = [:]
    for side in DiffSide.allCases {
      for (previousFile, link) in mapping.links(side).enumerated() {
        guard let link, let map = link.map, current.files.indices.contains(link.file),
          previous.files.indices.contains(previousFile),
          let blob = needsText(current.files[link.file], side), contents[blob] == nil
        else { continue }
        let before = sides[SideIndex(file: previousFile, side: side).slot]
        var sources = [Int32](repeating: 0, count: map.currentLineCount)
        let source: Fallback
        if let content = before.content {
          source = Fallback(content: content, highlight: before.highlight, sources: [])
          for line in stride(from: 1, through: map.currentLineCount, by: 1) {
            sources[line - 1] = Int32(map.source(of: line) ?? 0)
          }
        } else if let chained = before.fallback {
          source = chained
          for line in stride(from: 1, through: map.currentLineCount, by: 1) {
            sources[line - 1] = Int32(map.source(of: line).flatMap(chained.line(forCurrent:)) ?? 0)
          }
        } else {
          continue
        }
        fallbacks[SideIndex(file: link.file, side: side)] = Fallback(
          content: source.content, highlight: source.highlight, sources: sources)
      }
    }
    return fallbacks
  }

  // MARK: Mouse tracking

  /// Called by the view when a drag starts and ends. Refreshes wait while the mouse is down, because a
  /// drag keeps its anchor as a row of the document on screen.
  func mouseTrackingChanged(_ isTracking: Bool) {
    isTrackingMouse = isTracking
    guard !isTracking else { return }
    let waiters = mouseUpWaiters
    mouseUpWaiters = []
    for waiter in waiters { waiter.resume() }
  }

  /// Returns once no drag is in progress.
  public func waitForMouseUp() async {
    guard isTrackingMouse else { return }
    await withCheckedContinuation { mouseUpWaiters.append($0) }
  }

  /// Loads the text and colours the update's files near the viewport need, so swapping documents does not
  /// show placeholders or uncoloured text for a moment. Loading and highlighting each get at most `limit` on
  /// the injected clock; whatever is still missing arrives after the swap as usual.
  public func prefetch(for update: DocumentUpdate, limit: Duration = .milliseconds(250)) async {
    let mapping = update.mapping
    guard mapping.fromGeneration == document.generation, mapping.fates.count == document.rows.count else { return }
    let current = update.document
    var files = Set<Int>()
    for index in visibleRows where index < mapping.fates.count {
      if let row = mapping.fates[index].row, row < current.rows.count { files.insert(current.rows[row].fileIndex) }
    }
    var requests: [(blob: ObjectID, request: ContentRequest)] = []
    for file in files.sorted() {
      for side in DiffSide.allCases {
        guard let blob = needsText(current.files[file], side), contents[blob] == nil, !failedContent.contains(blob)
        else { continue }
        requests.append((blob, ContentRequest(comparison: current.comparison, file: current.files[file], side: side)))
      }
    }
    guard !requests.isEmpty else { return }
    let clock = clock
    let client = diffClient
    let repository = repository
    let pending = requests
    let loaded = await Self.withDeadline(limit, clock: clock) {
      await withTaskGroup(of: (ObjectID, FileContent?).self) { group in
        for (blob, request) in pending {
          group.addTask { (blob, try? await Self.loadContent(client, repository, request)) }
        }
        var results: [(ObjectID, FileContent)] = []
        for await (blob, content) in group { if let content { results.append((blob, content)) } }
        return results
      }
    }
    var batch: [HighlightRequest] = []
    for (blob, content) in loaded ?? [] {
      contents[blob] = content
      let path = requests.first { $0.blob == blob }.flatMap { $0.request.file.side($0.request.side)?.path } ?? ""
      let request = HighlightRequest(content: content, language: highlighter.language(path, content.lineCount > 0 ? content.line(1) : nil))
      if highlights[request.key] == nil { batch.append(request) }
    }
    guard !batch.isEmpty else { return }
    let highlighter = highlighter
    let requested = batch
    let results = await Self.withDeadline(limit, clock: clock) {
      var results: [HighlightResult] = []
      for await result in await Self.startHighlighting(highlighter, requested) { results.append(result) }
      return results
    }
    // Whatever the limit cut off is queued when the document is swapped in.
    for result in results ?? [] { highlights[result.key] = result }
  }

  /// Runs work for at most `limit` on `clock`, returning nil if the limit comes first. At the limit the work
  /// is cancelled, and whatever it was doing is dropped.
  nonisolated private static func withDeadline<Result: Sendable>(
    _ limit: Duration, clock: any Clock<Duration>, _ work: @escaping @Sendable () async -> Result
  ) async -> Result? {
    let finished = OnceFlag()
    return await withCheckedContinuation { (continuation: CheckedContinuation<Result?, Never>) in
      let resume = { @Sendable (result: Result?) in
        if finished.claim() { continuation.resume(returning: result) }
      }
      let worker = Task { resume(await work()) }
      Task {
        try? await clock.sleep(for: limit)
        worker.cancel()
        resume(nil)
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
    let unified = isUnified
    var target: DiffCursor?
    if let cursor, visibleRows.contains(cursor.row) || visibleRows.isEmpty {
      target = DiffNavigation.move(cursor, by: direction, in: rows, unified: unified)
    } else if !visibleRows.isEmpty {
      let row =
        switch direction {
        case .down: DiffNavigation.stop(atOrAfter: visibleRows.lowerBound, side: side, in: rows, unified: unified)
        case .up: DiffNavigation.stop(atOrBefore: visibleRows.upperBound - 1, side: side, in: rows, unified: unified)
        }
      target = row.map { DiffNavigation.normalized(DiffCursor(row: $0, side: side), in: rows, unified: unified) }
    } else {
      target = DiffNavigation.stop(atOrAfter: 0, side: side, in: rows, unified: unified).map {
        DiffNavigation.normalized(DiffCursor(row: $0, side: side), in: rows, unified: unified)
      }
    }
    guard let target else { return }
    let previous = cursor
    if extending || isExtendingLines {
      // A range stays on one side. Unified, the cursor still moves through the other side's lines, and the
      // range keeps the side it started on.
      let rangeSide = unified ? (selection?.granularity == .line ? selection?.side : previous?.side) ?? target.side : target.side
      let anchor =
        if let selection, selection.granularity == .line, selection.side == rangeSide { selection.anchor.row } else {
          previous?.row ?? target.row
        }
      setCursor(target, selection: .lines(side: rangeSide, from: anchor, to: target.row), reveal: true)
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
      case .up: DiffNavigation.stop(atOrAfter: 0, side: side, in: rows, unified: isUnified)
      case .down: DiffNavigation.stop(atOrBefore: rows.count - 1, side: side, in: rows, unified: isUnified)
      }
    guard let row else { return }
    isExtendingLines = false
    setCursor(DiffNavigation.normalized(DiffCursor(row: row, side: side), in: rows, unified: isUnified), selection: nil, reveal: true)
  }

  /// Moves the cursor to the other side, as `h` and `l` or the left and right arrows do. A line range
  /// ends, because a range stays on one side.
  func switchSide(to side: DiffSide) {
    guard let cursor else {
      moveCursor(.down)
      return
    }
    guard var target = DiffNavigation.switchSide(cursor, to: side, in: document) else { return }
    // Unified, an unchanged line shows only its new side, so switching on one changes nothing.
    target = DiffNavigation.normalized(target, in: document.rows, unified: isUnified)
    guard target != cursor else { return }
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
    let target =
      DiffNavigation.isStop(document.rows[row], side: side, unified: isUnified)
      ? DiffNavigation.normalized(DiffCursor(row: row, side: side), in: document.rows, unified: isUnified) : cursor
    setCursor(target, selection: nil, reveal: false)
  }

  /// Sets a selection made with the mouse. The cursor follows its moving end.
  func select(_ selection: DiffSelection?) {
    isExtendingLines = false
    var target = cursor
    if let selection, DiffNavigation.isStop(document.rows[selection.head.row], side: selection.side, unified: isUnified) {
      target = DiffNavigation.normalized(
        DiffCursor(row: selection.head.row, side: selection.side), in: document.rows, unified: isUnified)
    }
    setCursor(target, selection: selection.flatMap { $0.isEmpty ? nil : $0 }, reveal: false)
  }

  func setCursor(_ cursor: DiffCursor?, selection: DiffSelection?, reveal: Bool) {
    if cursor != self.cursor { displacedCursor = nil }
    let oldCursor = self.cursor
    let oldSelection = self.selection
    if oldCursor != cursor { self.cursor = cursor }
    if oldSelection != selection { self.selection = selection }
    if oldCursor != cursor || oldSelection != selection {
      view?.modelDidMoveCursor(from: oldCursor, to: cursor, selection: oldSelection, to: selection)
    }
    if reveal, let cursor { view?.modelRequestsReveal(.row(cursor.row)) }
    updateCurrentFile()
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
      return DiffNavigation.cursor(forChangeAt: first, preferring: .new, in: document.rows, unified: isUnified)
    }
    return DiffNavigation.change(
      from: origin, direction: direction, changeStarts: changeStarts, rows: document.rows, unified: isUnified)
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
    /// Scroll as little as possible to show an attachment.
    case attachment(String)
    /// Scroll as little as possible to show a character of a row's line on a side: its visual line when lines
    /// wrap, and otherwise the row.
    case text(row: Int, side: DiffSide, offset: Int)
  }
}

/// What the model tells its view.
@MainActor
protocol DiffModelView: AnyObject {
  /// The document was replaced, such as by a reload. `row` gives the new row that shows what a previous
  /// row showed, so the view can keep the reader's place.
  func modelDidReplaceDocument(previousCursor: DiffCursor?, row: (Int) -> Int?)
  /// Unchanged lines were revealed: the files are the same, and `row` gives each previous row's new row.
  /// The top of the viewport stays where it was, so the revealed lines push what is below them down.
  func modelDidRevealLines(previousCursor: DiffCursor?, row: (Int) -> Int?)
  /// Text or colours arrived for one side or both sides of a file.
  func modelDidLoadText(fileIndex: Int)
  func modelDidMoveCursor(from: DiffCursor?, to: DiffCursor?, selection: DiffSelection?, to: DiffSelection?)
  func modelRequestsReveal(_ reveal: DiffViewModel.Reveal)
  /// The attachments changed: some were added or removed, or moved to other rows.
  func modelDidChangeAttachments()
  /// Make the diff the first responder, such as after a comment is saved.
  func modelRequestsFocus()
  /// The search's matches or its current match changed, so rows on screen may draw differently.
  func modelDidChangeSearch()
  /// The reader asked to comment on a line that cannot take one. The view says why, at the line.
  func modelExplainsNoComment(_ reason: String, row: Int, side: DiffSide)
}

/// Finds, in a replacement document, the row that shows what a row of the previous one showed: the same
/// file by path, then the same line on a side. Used where no row mapping exists, such as a reload.
nonisolated struct LineLocator {
  let previous: DiffDocument
  let current: DiffDocument
  private let filesByPath: [String: Int]

  init(previous: DiffDocument, current: DiffDocument) {
    self.previous = previous
    self.current = current
    filesByPath = Dictionary(current.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
  }

  /// The current file with the same path as a previous one.
  func file(previous index: Int) -> Int? {
    previous.files.indices.contains(index) ? filesByPath[previous.files[index].path] : nil
  }

  /// The current row showing the same line as a previous row, or the same kind of row in the same file.
  /// It falls back to the file's header, and is nil when the file left the diff.
  ///
  /// The old side is tried first, whatever `side` is. Its numbers only move when the base moves, while
  /// lines added above shift every new-side number below them. A row with only a new-side line is found by
  /// that number, which is a guess until a row mapping is available.
  func row(previous index: Int, side: DiffSide) -> Int? {
    guard previous.rows.indices.contains(index) else { return nil }
    let row = previous.rows[index]
    guard let file = file(previous: row.fileIndex) else { return nil }
    let range = current.files[file].rows
    if row.kind == .fileHeader { return range.lowerBound }
    for candidate in [DiffSide.old, .new] {
      if let line = row.line(on: candidate), let found = current.rowIndex(fileIndex: file, side: candidate, line: line) {
        return found
      }
    }
    if row.kind == .notice, range.count > 1 { return range.lowerBound + 1 }
    return range.lowerBound
  }
}

/// True the first time it is claimed, and false after, from any thread.
nonisolated final class OnceFlag: Sendable {
  private let claimed = Mutex(false)

  func claim() -> Bool {
    claimed.withLock { claimed in
      defer { claimed = true }
      return !claimed
    }
  }
}

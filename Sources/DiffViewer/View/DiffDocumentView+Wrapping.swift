import AppKit
import Git

/// Wrapping long lines to the width of their column (issue #44).
///
/// A wrapped line keeps one row: its number and mark are on the first visual line, and the row is as tall as
/// its taller side. Each row's visual lines come from ``LineWrapper``, which the drawing and hit-testing use
/// too. Rows whose text has not arrived count one line until it does.
///
/// The counts are worked out from a ``WrapSource``, a snapshot of the document and its loaded text. Rows near
/// the viewport are counted at once, so what is on screen is right straight away, and the rest off the main
/// actor when there are many, so resizing a window of a very long diff never blocks it.
extension DiffDocumentView {
  /// More rows than this, or more text than ``wrapBytesCountedAtOnce``, are counted off the main actor.
  static let wrapRowsCountedAtOnce = 4_000
  /// About a millisecond of counting. A few very long lines, such as minified code, pass it with few rows.
  static let wrapBytesCountedAtOnce = 256 * 1024

  /// The columns a side's text wraps to: its width less the inset on either side, in characters.
  func wrapColumns(_ side: DiffSide) -> Int {
    Int(max(0, columns.text(side).width - metrics.textInset * 2) / metrics.advance)
  }

  /// Where a row's line on a side breaks, or nil when lines do not wrap or the side shows no text.
  func wrap(row: DiffRow, side: DiffSide) -> WrappedLine? {
    guard wrapsLines, let source = drawnLine(row: row, side: side) else { return nil }
    let key = WrapKey(blob: source.content.id, line: source.line, columns: wrapColumns(side))
    if let known = wrapCache[key] { return known }
    let wrapped = LineWrapper.wrap(source.content.lineBytes(source.line), columns: key.columns)
    // The rows on screen need far fewer; dropping them all costs one more wrap each.
    if wrapCache.count >= 20_000 { wrapCache.removeAll(keepingCapacity: true) }
    wrapCache[key] = wrapped
    return wrapped
  }

  /// The vertical span of the visual line that holds a character of a wrapped row, in document coordinates.
  /// Nil when the row's line on that side does not wrap.
  func textSpan(row index: Int, side: DiffSide, offset: Int) -> Range<CGFloat>? {
    guard index < layout.rowCount, let wrap = wrap(row: model.document.rows[index], side: side), wrap.lineCount > 1
    else { return nil }
    let top = layout.top(of: index) + CGFloat(wrap.visualLine(containing: offset)) * metrics.lineHeight
    return top..<(top + metrics.lineHeight)
  }

  /// A snapshot of what the counts depend on, for counting off the main actor.
  func wrapSource() -> WrapSource {
    let document = model.document
    var sides: [[WrapSource.Text?]] = []
    sides.reserveCapacity(document.files.count)
    for fileIndex in document.files.indices {
      sides.append(
        DiffSide.allCases.map { side in
          let text = model.text(file: fileIndex, side: side)
          if let content = text.content { return .content(content) }
          if let fallback = text.fallback { return .fallback(fallback.content, sources: fallback.sources) }
          return nil
        })
    }
    return WrapSource(
      rows: document.rows, sides: sides, unified: columns.unified,
      columns: [wrapColumns(.old), wrapColumns(.new)])
  }

  /// Works out every row's visual lines again, such as after the width or the setting changed, and lays the
  /// rows out to fit, keeping the reader's place.
  func rewrap() {
    let activity = ActivityLog.shared.begin("wrapping lines")
    defer { ActivityLog.shared.end(activity) }
    recountLines()
    applyLineCounts()
  }

  /// Works out the rows' visual lines into ``lineCounts`` without laying them out. A long document's rows
  /// near the viewport are counted now and the rest off the main actor, which lays them out when done. With
  /// `wrapsLines` off, every row is one line.
  func recountLines() {
    wrapGeneration += 1
    wrapTask?.cancel()
    wrapTask = nil
    filesLoadedWhileCounting = []
    wrapCache.removeAll(keepingCapacity: true)
    guard wrapsLines else {
      lineCounts = []
      return
    }
    let source = wrapSource()
    let rowCount = source.rows.count
    if rowCount <= Self.wrapRowsCountedAtOnce,
      source.byteCount(in: 0..<rowCount, limit: Self.wrapBytesCountedAtOnce) <= Self.wrapBytesCountedAtOnce
    {
      lineCounts = source.lineCounts(in: 0..<rowCount)
      return
    }
    if lineCounts.count != rowCount { lineCounts = Array(repeating: 1, count: rowCount) }
    // What is on screen first, then the rest.
    let rect = tilingRect
    let near = layout.rowCount == rowCount
      ? layout.rows(overlapping: rect.minY - rect.height, rect.maxY + rect.height) : 0..<min(rowCount, 200)
    let nearCounts = source.lineCounts(in: near)
    for (offset, row) in near.enumerated() { lineCounts[row] = nearCounts[offset] }
    let generation = wrapGeneration
    wrapTask = Task { [weak self] in
      let counted = await Self.countLines(source)
      guard let self, let counts = counted, !Task.isCancelled, self.wrapGeneration == generation else { return }
      self.wrapTask = nil
      self.lineCounts = counts
      // Text that arrived meanwhile is not in the snapshot.
      let source = self.wrapSource()
      for file in self.filesLoadedWhileCounting where file < source.sides.count {
        let rows = self.model.document.files[file].rows
        for (offset, count) in source.lineCounts(in: rows).enumerated() { self.lineCounts[rows.lowerBound + offset] = count }
      }
      self.filesLoadedWhileCounting = []
      self.applyLineCounts()
    }
  }

  /// Counts again the rows of one file, whose text has just arrived.
  func rewrap(file fileIndex: Int) {
    guard wrapsLines, model.document.files.indices.contains(fileIndex) else { return }
    let activity = ActivityLog.shared.begin("wrapping lines")
    defer { ActivityLog.shared.end(activity) }
    let rows = model.document.files[fileIndex].rows
    let source = wrapSource()
    guard rows.count <= Self.wrapRowsCountedAtOnce, lineCounts.count == model.document.rows.count,
      source.byteCount(in: rows, limit: Self.wrapBytesCountedAtOnce) <= Self.wrapBytesCountedAtOnce
    else {
      rewrap()
      return
    }
    // The count running off the main actor has this file's old text, so it is counted again when that lands.
    if wrapTask != nil { filesLoadedWhileCounting.insert(fileIndex) }
    let counts = source.lineCounts(in: rows)
    var changed = false
    for (offset, row) in rows.enumerated() where lineCounts[row] != counts[offset] {
      lineCounts[row] = counts[offset]
      changed = true
    }
    if changed { applyLineCounts() }
  }

  @concurrent
  nonisolated private static func countLines(_ source: WrapSource) async -> [Int32]? {
    source.lineCountsUnlessCancelled()
  }

  /// Gives the rows their counted heights, keeping the row being read where it is on screen.
  func applyLineCounts() {
    let reading = scrollView?.readingViewport
    let anchor = reading.flatMap { layout.row(at: $0.minY) }
    let offset = anchor.map { layout.top(of: $0) - (reading?.minY ?? 0) }
    guard layout.setLineCounts(lineCounts) else { return }
    resizeToFit()
    positionAttachments()
    if let anchor, let offset, let scrollView, anchor < layout.rowCount {
      scrollView.scroll(toVisibleTop: layout.top(of: anchor) - offset - metrics.rows.headerHeight, forCommand: true)
    }
    tile(forceUpdate: true)
  }
}

/// A wrapped line's cache key: the line's text, and the columns it wraps to.
struct WrapKey: Hashable {
  var blob: ObjectID
  var line: Int
  var columns: Int
}

/// What the row heights of wrapped lines depend on: the rows, the text each side draws, and each side's
/// columns. It is a value, so the counting can run off the main actor.
nonisolated struct WrapSource: Sendable {
  /// A side's text: its own, or while that loads, the previous version's lines (see
  /// ``DiffViewModel/Fallback``).
  enum Text: Sendable {
    case content(FileContent)
    case fallback(FileContent, sources: [Int32])
  }

  var rows: [DiffRow]
  /// By file, the old and new sides' text.
  var sides: [[Text?]]
  var unified: Bool
  /// The old and new sides' columns.
  var columns: [Int]

  /// Each row's visual lines: its taller side's, unified the side it draws, and one for rows without text.
  func lineCounts(in range: Range<Int>) -> [Int32] {
    range.map(lineCount(row:))
  }

  private func lineCount(row index: Int) -> Int32 {
    let row = rows[index]
    guard row.kind == .context || row.kind == .change else { return 1 }
    var lines = 1
    for side in drawnSides(row) {
      guard let number = row.line(on: side), let bytes = lineBytes(file: row.fileIndex, side: side, line: number)
      else { continue }
      lines = max(lines, LineWrapper.wrap(bytes, columns: columns[side == .old ? 0 : 1]).lineCount)
    }
    return Int32(lines)
  }

  /// Every row's visual lines, or nil once the current task is cancelled, such as when a live resize has
  /// started a newer count. It checks before every row, because one row can be megabytes of minified code.
  func lineCountsUnlessCancelled() -> [Int32]? {
    var counts: [Int32] = []
    counts.reserveCapacity(rows.count)
    for index in rows.indices {
      if Task.isCancelled { return nil }
      counts.append(lineCount(row: index))
    }
    return counts
  }

  /// The bytes of the lines the rows show, up to just past `limit`, to decide where to count them.
  func byteCount(in range: Range<Int>, limit: Int) -> Int {
    var total = 0
    for index in range {
      let row = rows[index]
      guard row.kind == .context || row.kind == .change else { continue }
      for side in drawnSides(row) {
        guard let number = row.line(on: side) else { continue }
        total += lineBytes(file: row.fileIndex, side: side, line: number)?.count ?? 0
      }
      if total > limit { return total }
    }
    return total
  }

  /// Unified, a change row draws its one side and a context row its new side. Side by side, both.
  private func drawnSides(_ row: DiffRow) -> [DiffSide] {
    guard unified else { return DiffSide.allCases }
    return [row.newLine != nil ? .new : .old]
  }

  private func lineBytes(file: Int, side: DiffSide, line: Int) -> ArraySlice<UInt8>? {
    guard sides.indices.contains(file) else { return nil }
    switch sides[file][side == .old ? 0 : 1] {
    case let .content(content)?:
      return line <= content.lineCount ? content.lineBytes(line) : nil
    case let .fallback(content, sources)?:
      guard line >= 1, line <= sources.count, sources[line - 1] > 0, Int(sources[line - 1]) <= content.lineCount
      else { return nil }
      return content.lineBytes(Int(sources[line - 1]))
    case nil:
      return nil
    }
  }
}

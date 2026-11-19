import CoreGraphics
import Git

/// The heights the layout gives each kind of row.
nonisolated struct RowMetrics: Hashable, Sendable {
  var lineHeight: CGFloat
  var headerHeight: CGFloat
  var collapsedHeight: CGFloat
  var noticeHeight: CGFloat

  func height(of kind: DiffRow.Kind) -> CGFloat {
    switch kind {
    case .fileHeader: headerHeight
    case .notice: noticeHeight
    case .collapsed: collapsedHeight
    case .context, .change: lineHeight
    }
  }
}

/// The vertical layout of a document's rows, and of the space for inline views between them.
///
/// Row tops are a prefix sum, so finding the row at a point is a binary search and the document's height
/// is the last entry. A row's own height depends on its kind, and for a line row on how many visual lines
/// its taller side wraps to (see ``WrappedLine``), one when lines don't wrap.
///
/// Inline views, such as comment threads, sit in extra space below a row, or above the first row. A row's
/// slot runs from its top to the next row's top: the row itself, then any extra space below it.
nonisolated struct RowLayout: Sendable, Equatable {
  let metrics: RowMetrics
  /// The top of each row, then the bottom of the last slot. The count is the row count plus one.
  private(set) var tops: [CGFloat]
  /// Each file's header row, in file order.
  private(set) var headerRows: [Int]
  /// Each row's file, so a lookup does not need the document.
  private let fileOfRow: [Int32]
  /// Each row's own height, without the extra space below it.
  private var rowHeights: [Float]
  /// Each row's kind, so wrapping can change line rows' heights.
  private let isLineRow: [Bool]
  /// Extra space below rows, by row. ``aboveFirstRow`` is the space above the first row.
  private(set) var extras: [Int: CGFloat] = [:]

  /// The key in ``extras`` for space above the first row.
  static let aboveFirstRow = -1

  init(document: DiffDocument, metrics: RowMetrics, extras: [Int: CGFloat] = [:], lineCounts: [Int32] = []) {
    self.init(
      rows: document.rows, headerRows: document.files.map(\.rows.lowerBound), metrics: metrics, extras: extras,
      lineCounts: lineCounts)
  }

  /// `lineCounts` gives each row's visual lines when lines wrap, by row. Missing rows, and an empty array, take
  /// one.
  init(rows: [DiffRow], headerRows: [Int], metrics: RowMetrics, extras: [Int: CGFloat] = [:], lineCounts: [Int32] = []) {
    self.metrics = metrics
    self.headerRows = headerRows
    var fileOfRow: [Int32] = []
    fileOfRow.reserveCapacity(rows.count)
    var rowHeights: [Float] = []
    rowHeights.reserveCapacity(rows.count)
    var isLineRow: [Bool] = []
    isLineRow.reserveCapacity(rows.count)
    for (index, row) in rows.enumerated() {
      let isLine = row.kind == .context || row.kind == .change
      let lines = isLine && index < lineCounts.count ? max(1, lineCounts[index]) : 1
      rowHeights.append(Float(metrics.height(of: row.kind)) * Float(lines))
      fileOfRow.append(Int32(row.fileIndex))
      isLineRow.append(isLine)
    }
    self.fileOfRow = fileOfRow
    self.rowHeights = rowHeights
    self.isLineRow = isLineRow
    self.tops = []
    setExtras(extras)
  }

  /// Gives line rows the heights of their visual lines, by row, and recomputes every top. Returns whether any
  /// height changed.
  @discardableResult
  mutating func setLineCounts(_ lineCounts: [Int32]) -> Bool {
    var changed = false
    for index in rowHeights.indices where isLineRow[index] {
      let lines = index < lineCounts.count ? max(1, lineCounts[index]) : 1
      let height = Float(metrics.lineHeight) * Float(lines)
      if rowHeights[index] != height {
        rowHeights[index] = height
        changed = true
      }
    }
    if changed { setExtras(extras) }
    return changed
  }

  /// Replaces all extra space, and recomputes every top. Rows past the end are ignored.
  mutating func setExtras(_ extras: [Int: CGFloat]) {
    self.extras = extras.filter { ($0.key == Self.aboveFirstRow || $0.key < rowHeights.count) && $0.value > 0 }
    var tops: [CGFloat] = []
    tops.reserveCapacity(rowHeights.count + 1)
    var y = self.extras[Self.aboveFirstRow] ?? 0
    for (row, height) in rowHeights.enumerated() {
      tops.append(y)
      y += CGFloat(height) + (self.extras[row] ?? 0)
    }
    tops.append(y)
    self.tops = tops
  }

  /// Changes the extra space below one row, or above the first, and moves only the rows after it.
  mutating func setExtra(_ extra: CGFloat, below row: Int) {
    guard row == Self.aboveFirstRow || (0..<rowHeights.count).contains(row) else { return }
    let old = extras[row] ?? 0
    let new = max(0, extra)
    guard new != old else { return }
    extras[row] = new > 0 ? new : nil
    let delta = new - old
    for index in (row + 1)..<tops.count { tops[index] += delta }
  }

  var rowCount: Int { tops.count - 1 }
  var height: CGFloat { tops[tops.count - 1] }
  var isEmpty: Bool { rowCount == 0 }

  func top(of row: Int) -> CGFloat { tops[row] }
  /// The row's own height, without the extra space below it.
  func height(of row: Int) -> CGFloat { CGFloat(rowHeights[row]) }
  /// The bottom of the row itself, where the extra space below it starts.
  func bottom(of row: Int) -> CGFloat { tops[row] + CGFloat(rowHeights[row]) }
  /// The top of the extra space above the first row, or below `row`.
  func extraTop(below row: Int) -> CGFloat { row == Self.aboveFirstRow ? 0 : bottom(of: row) }
  func file(of row: Int) -> Int { Int(fileOfRow[row]) }

  /// The row that contains a y position. Positions above the first row give the first row, and positions
  /// at or below the end give the last. Nil only for an empty document.
  func row(at y: CGFloat) -> Int? {
    guard !isEmpty else { return nil }
    // The last row whose top is at or above y.
    var low = 0
    var high = rowCount - 1
    while low < high {
      let middle = (low + high + 1) / 2
      if tops[middle] <= y { low = middle } else { high = middle - 1 }
    }
    return low
  }

  /// The row at the reading line, a fraction of the way down a viewport, which decides the current file when
  /// the cursor is off screen. Scrolled to the bottom of a document taller than the viewport, it is the last
  /// row, so a short last file becomes current, as scroll-spy tables of contents do.
  func readingRow(viewportTop top: CGFloat, height viewportHeight: CGFloat, fraction: CGFloat) -> Int? {
    guard !isEmpty else { return nil }
    if height > viewportHeight, top + viewportHeight >= height - 0.5 { return rowCount - 1 }
    return row(at: top + viewportHeight * fraction)
  }

  /// The rows that overlap a vertical span, including a row that only touches its top edge.
  func rows(overlapping minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
    guard let first = row(at: minY), let last = row(at: max(minY, maxY)) else { return 0..<0 }
    // A row that starts exactly at maxY is not visible.
    let end = last > first && tops[last] >= maxY ? last : last + 1
    return first..<end
  }

  /// The rows wholly inside a vertical span.
  func rows(within minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
    let overlapping = rows(overlapping: minY, maxY)
    var lower = overlapping.lowerBound
    var upper = overlapping.upperBound
    if lower < upper, tops[lower] < minY { lower += 1 }
    if upper > lower, tops[upper] > maxY { upper -= 1 }
    return lower..<max(lower, upper)
  }

  /// The header that sticks to the top of the viewport when the viewport's top edge is at `y`.
  ///
  /// It belongs to the file of the row at `y`. As the next file's header comes within one header height
  /// of the top, it pushes the sticky header up: `offset` is how far, as zero or a negative distance.
  func stickyHeader(atTop y: CGFloat) -> StickyHeader? {
    guard let row = row(at: max(tops[0], y)) else { return nil }
    let file = file(of: row)
    var offset: CGFloat = 0
    if file + 1 < headerRows.count {
      let distance = tops[headerRows[file + 1]] - max(tops[0], y)
      offset = min(0, distance - metrics.headerHeight)
    }
    return StickyHeader(fileIndex: file, headerRow: headerRows[file], offset: offset)
  }

  /// The y position that puts a row at the top of the viewport, below the sticky header for line rows.
  func scrollTarget(revealingAtTop row: Int) -> CGFloat {
    let covered = headerRows.contains(row) ? 0 : metrics.headerHeight
    return max(0, tops[row] - covered)
  }

  /// The smallest scroll that brings a row fully into a viewport whose top is at `y`.
  ///
  /// The top `topObscured` points are covered, by the sticky header, and `margin` points of context are
  /// kept on both sides when the viewport is tall enough. Nil means no scroll is needed.
  func scrollTarget(
    revealing row: Int, viewportTop y: CGFloat, viewportHeight: CGFloat, topObscured: CGFloat, margin: CGFloat
  ) -> CGFloat? {
    scrollTarget(
      revealingFrom: tops[row], to: bottom(of: row), viewportTop: y, viewportHeight: viewportHeight,
      topObscured: topObscured, margin: margin)
  }

  /// The smallest scroll that brings a vertical span into view, such as an inline view. A span taller than
  /// the viewport shows its top.
  func scrollTarget(
    revealingFrom spanTop: CGFloat, to spanBottom: CGFloat, viewportTop y: CGFloat, viewportHeight: CGFloat,
    topObscured: CGFloat, margin: CGFloat
  ) -> CGFloat? {
    let usable = viewportHeight - topObscured
    let margin = max(0, min(margin, (usable - (spanBottom - spanTop)) / 2))
    let top = spanTop - margin
    let bottom = spanBottom + margin
    var target: CGFloat?
    if top < y + topObscured || bottom - top > usable {
      target = max(0, top - topObscured)
    } else if bottom > y + viewportHeight {
      target = min(max(0, height - viewportHeight), bottom - viewportHeight)
    }
    return target == y ? nil : target
  }
}

/// Which file header sticks to the top of the viewport, and how far the next header pushes it up.
nonisolated struct StickyHeader: Hashable, Sendable {
  var fileIndex: Int
  var headerRow: Int
  var offset: CGFloat
}

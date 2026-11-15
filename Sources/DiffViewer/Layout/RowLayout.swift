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

/// The vertical layout of a document's rows.
///
/// Row tops are a prefix sum, so finding the row at a point is a binary search and the document's height
/// is the last entry. Rows never wrap in milestone 1, so a row's height depends only on its kind.
nonisolated struct RowLayout: Sendable, Equatable {
  let metrics: RowMetrics
  /// The top of each row, then the bottom of the last one. The count is the row count plus one.
  private(set) var tops: [CGFloat]
  /// Each file's header row, in file order.
  private(set) var headerRows: [Int]
  /// Each row's file, so a lookup does not need the document.
  private let fileOfRow: [Int32]

  init(document: DiffDocument, metrics: RowMetrics) {
    self.init(rows: document.rows, headerRows: document.files.map(\.rows.lowerBound), metrics: metrics)
  }

  init(rows: [DiffRow], headerRows: [Int], metrics: RowMetrics) {
    self.metrics = metrics
    self.headerRows = headerRows
    var tops: [CGFloat] = []
    tops.reserveCapacity(rows.count + 1)
    var fileOfRow: [Int32] = []
    fileOfRow.reserveCapacity(rows.count)
    var y: CGFloat = 0
    for row in rows {
      tops.append(y)
      y += metrics.height(of: row.kind)
      fileOfRow.append(Int32(row.fileIndex))
    }
    tops.append(y)
    self.tops = tops
    self.fileOfRow = fileOfRow
  }

  var rowCount: Int { tops.count - 1 }
  var height: CGFloat { tops[tops.count - 1] }
  var isEmpty: Bool { rowCount == 0 }

  func top(of row: Int) -> CGFloat { tops[row] }
  func bottom(of row: Int) -> CGFloat { tops[row + 1] }
  func height(of row: Int) -> CGFloat { tops[row + 1] - tops[row] }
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
    guard let row = row(at: max(0, y)) else { return nil }
    let file = file(of: row)
    var offset: CGFloat = 0
    if file + 1 < headerRows.count {
      let distance = tops[headerRows[file + 1]] - max(0, y)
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
    let usable = viewportHeight - topObscured
    let margin = max(0, min(margin, (usable - height(of: row)) / 2))
    let top = tops[row] - margin
    let bottom = tops[row + 1] + margin
    var target: CGFloat?
    if top < y + topObscured {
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

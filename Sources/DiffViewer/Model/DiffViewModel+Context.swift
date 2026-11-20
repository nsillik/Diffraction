import Git

/// How much of a collapsed region of unchanged lines to show (see docs/ux.md, "Expanding context").
nonisolated public enum ContextExpansion: Hashable, Sendable {
  /// Every hidden line.
  case all
  /// The first lines of the region, which continue down from what is above it.
  case first(Int)
  /// The last lines of the region, which continue up from what is below it.
  case last(Int)

  /// How many lines "Show First" and "Show Last" show at a time.
  public static let step = 20

  /// The name of the command, for buttons, menus, and VoiceOver.
  public var title: String {
    switch self {
    case .all: "Show All Hidden Lines"
    case let .first(count): "Show First \(count) Hidden Lines"
    case let .last(count): "Show Last \(count) Hidden Lines"
    }
  }

  /// The short name drawn on a collapsed row.
  var shortTitle: String {
    switch self {
    case .all: "Show All"
    case let .first(count): "Show First \(count)"
    case let .last(count): "Show Last \(count)"
    }
  }
}

/// A button drawn on a row that spans both sides: a way to show a collapsed row's lines, or Show Diff on a
/// collapsed generated file.
nonisolated public enum RowButton: Hashable, Sendable {
  case expand(ContextExpansion)
  case showDiff
  /// Shows a Git LFS file's pointers as a text diff, as Show Diff does for a generated file.
  case showPointerDiff
  /// Opens an image file in the image diff.
  case showImage

  var shortTitle: String {
    switch self {
    case let .expand(expansion): expansion.shortTitle
    case .showDiff: "Show Diff"
    case .showPointerDiff: "Show Pointer Diff"
    case .showImage: "Show Image"
    }
  }
}

extension DiffViewModel {
  /// Whether a row is the notice of a file shown collapsed, whose text diff Show Diff opens: a generated file,
  /// or a Git LFS file that is not an image, whose pointers' diff Show Pointer Diff opens.
  public func isGeneratedNotice(_ index: Int) -> Bool {
    guard document.rows.indices.contains(index), document.rows[index].kind == .notice else { return false }
    let file = document.files[document.rows[index].fileIndex]
    if case .generated = file.content { return true }
    if case .lfs = file.content, file.imageFormat == nil { return true }
    return false
  }

  /// Whether a row is the notice of a Git LFS file that is not an image.
  public func isLFSNotice(_ index: Int) -> Bool {
    guard isGeneratedNotice(index) else { return false }
    if case .lfs = document.files[document.rows[index].fileIndex].content { return true }
    return false
  }

  /// Asks the window to show a collapsed file's diff, as its Show Diff button does. The window reloads with
  /// the file shown, and it stays shown across refreshes.
  public func showGeneratedFile(row index: Int) {
    guard isGeneratedNotice(index) else { return }
    generatedFileShowRequested?(document.files[document.rows[index].fileIndex].path)
  }

  /// Whether a row is an image file's notice, which Show Image opens.
  public func isImageNotice(_ index: Int) -> Bool {
    guard document.rows.indices.contains(index), document.rows[index].kind == .notice else { return false }
    return document.files[document.rows[index].fileIndex].imageFormat != nil
  }

  /// Asks the window to show an image file in the image diff, as its Show Image button does.
  public func showImage(row index: Int) {
    guard isImageNotice(index) else { return }
    imageShowRequested?(document.files[document.rows[index].fileIndex].path)
  }

  /// The collapsed row under the cursor, if the cursor is on one.
  public var collapsedRowAtCursor: Int? {
    guard let cursor, document.rows.indices.contains(cursor.row), document.rows[cursor.row].kind == .collapsed else {
      return nil
    }
    return cursor.row
  }

  /// What a collapsed row offers: showing every hidden line, and for a long region, the first or last
  /// ``ContextExpansion/step`` lines.
  public func expansions(forCollapsedRow index: Int) -> [ContextExpansion] {
    guard document.rows.indices.contains(index), document.rows[index].kind == .collapsed,
      let hidden = document.hiddenLines(collapsedRow: index).old
    else { return [] }
    // A step that would leave too few lines to collapse shows them all instead, so it is not offered.
    guard hidden.count >= ContextExpansion.step + DiffDocument.shortestCollapsedRegion else { return [.all] }
    return [.all, .first(ContextExpansion.step), .last(ContextExpansion.step)]
  }

  /// Shows hidden lines of the collapsed row under the cursor. False when the cursor is not on one.
  @discardableResult
  public func expandAtCursor(_ expansion: ContextExpansion) -> Bool {
    guard let row = collapsedRowAtCursor else { return false }
    expand(collapsedRow: row, expansion, movingCursor: true)
    return true
  }

  /// Shows hidden lines of a collapsed row.
  ///
  /// Lines the step would leave hidden, if too few to collapse, are shown too. The lines stay shown across
  /// live refresh and reloads. With `movingCursor`, or when the cursor is on the row, the cursor stays on
  /// what is left of the region, so asking again shows more, or goes to the first line shown when nothing
  /// is left.
  public func expand(collapsedRow index: Int, _ expansion: ContextExpansion, movingCursor: Bool = false) {
    guard document.rows.indices.contains(index), document.rows[index].kind == .collapsed,
      let hidden = document.hiddenLines(collapsedRow: index).old
    else { return }
    let region = hidden.lowerBound..<(hidden.upperBound + 1)
    var lines: Range<Int>
    switch expansion {
    case .all: lines = region
    case let .first(count): lines = region.lowerBound..<min(region.upperBound, region.lowerBound + max(1, count))
    case let .last(count): lines = max(region.lowerBound, region.upperBound - max(1, count))..<region.upperBound
    }
    if region.count - lines.count < DiffDocument.shortestCollapsedRegion { lines = region }

    var revealed = document.revealing([document.rows[index].fileIndex: [lines]])
    let added = revealed.rows.count - document.rows.count
    guard revealed.revealedLines != document.revealedLines else { return }
    revealed.generation = document.generation + 1
    // The collapsed row became the rows from `index` through `index + added`.
    let replaced = index...(index + added)
    let remaining = replaced.first { revealed.rows[$0].kind == .collapsed }
    let firstShown = replaced.first { revealed.rows[$0].kind == .context } ?? index
    let target = remaining ?? firstShown
    let rowMap: (Int) -> Int? = { row in row < index ? row : row == index ? target : row + added }

    let onRow = cursor?.row == index
    let side = cursor?.side ?? .new
    if currentHiddenRow == index { selectsMatchAfterReveal = true }
    let newCursor =
      movingCursor || onRow ? DiffCursor(row: target, side: side) : cursor.map { DiffCursor(row: rowMap($0.row) ?? $0.row, side: $0.side) }
    showRevealedLines(revealed, cursor: newCursor, rowMap: rowMap, revealCursor: movingCursor || onRow)
  }
}

import Foundation

/// How one side of a previous file continues in the current document.
public struct FileLink: Sendable {
  /// The current file's index.
  public var file: Int
  /// Line map from the previous version of this side to the current one. Nil when either is not text.
  public var map: LineMap?
  /// Whether the link was found by content because the path changed between refreshes.
  public var renamed: Bool
}

extension RowMapping {
  /// The current row that shows the same line as one side of a previous row, for carrying a cursor or a
  /// selection end across a refresh. It falls back to the row's fate, then to its surviving neighbours.
  public func row(forPreviousRow index: Int, side: DiffSide, in previous: DiffDocument, current: DiffDocument) -> Int? {
    let row = previous.rows[index]
    if let line = row.line(on: side), let link = links(side)[row.fileIndex], let target = link.map?.destination(of: line).line,
      let found = current.rowIndex(fileIndex: link.file, side: side, line: target)
    {
      return found
    }
    switch fates[index] {
    case let .same(row), let .changed(row): return row
    case let .gone(before, after): return after ?? before
    }
  }

  public func links(_ side: DiffSide) -> [FileLink?] { side == .old ? oldLinks : newLinks }
}

/// Maps the rows of one document onto the next (see docs/tech-stack.md, "Row identity and live refresh").
enum RowMatcher {
  /// Loads one side's content of one file of a document, or nil when it has none.
  typealias ContentLoader = @Sendable (_ document: DiffDocument, _ file: Int, _ side: DiffSide) async throws -> FileContent?

  /// Builds the mapping, and gives the current document's rows the ids of the previous rows they continue.
  static func match(
    previous: DiffDocument,
    current: DiffDocument,
    content: ContentLoader
  ) async throws -> DocumentUpdate {
    let (oldLinks, newLinks) = try await links(previous: previous, current: current, content: content)
    // Lines the reader revealed stay revealed, so expanded context survives a refresh.
    let current = current.carryingRevealedLines(from: previous, oldLinks: oldLinks).laidOut(previous.layout).document
    var rowIndex = RowIndex(document: current)

    var fates = [RowFate](repeating: .gone(before: nil, after: nil), count: previous.rows.count)
    for (index, row) in previous.rows.enumerated() {
      let file = row.fileIndex
      let oldLink = oldLinks[file]
      let newLink = newLinks[file]
      switch row.kind {
      case .fileHeader, .notice:
        guard let target = oldLink?.file ?? newLink?.file else { continue }
        let before = previous.files[file]
        let after = current.files[target]
        let sameHeader =
          before.old?.path == after.old?.path && before.new?.path == after.new?.path && before.status == after.status
          && before.old?.mode == after.old?.mode && before.new?.mode == after.new?.mode
        if row.kind == .fileHeader {
          fates[index] = sameHeader ? .same(after.rows.lowerBound) : .changed(after.rows.lowerBound)
        } else {
          let hasNotice = after.rows.count > 1 && current.rows[after.rows.lowerBound + 1].kind == .notice
          let target = after.rows.lowerBound + (hasNotice ? 1 : 0)
          let same =
            hasNotice && sameHeader && before.content == after.content && before.old?.blob == after.old?.blob
            && before.new?.blob == after.new?.blob
          fates[index] = same ? .same(target) : .changed(target)
        }

      case .collapsed:
        let hidden = previous.hiddenLines(collapsedRow: index)
        let old = rowIndex.row(for: row.oldLine, link: oldLink, side: .old)
        let new = rowIndex.row(for: row.newLine, link: newLink, side: .new)
        guard let hit = old ?? new else { continue }
        var same = false
        if current.rows[hit.row].kind == .collapsed, let oldMap = oldLink?.map, let newMap = newLink?.map,
          let oldHidden = hidden.old, let newHidden = hidden.new
        {
          let target = current.hiddenLines(collapsedRow: hit.row)
          same =
            oldMap.destination(of: oldHidden.lowerBound) == .exact(target.old?.lowerBound ?? -1)
            && oldMap.destination(of: oldHidden.upperBound) == .exact(target.old?.upperBound ?? -1)
            && newMap.destination(of: newHidden.lowerBound) == .exact(target.new?.lowerBound ?? -1)
            && newMap.destination(of: newHidden.upperBound) == .exact(target.new?.upperBound ?? -1)
        }
        fates[index] = same ? .same(hit.row) : .changed(hit.row)

      case .context, .change:
        let old = rowIndex.row(for: row.oldLine, link: oldLink, side: .old)
        let new = rowIndex.row(for: row.newLine, link: newLink, side: .new)
        let oldSurvives = old?.destination.line != nil
        let newSurvives = new?.destination.line != nil
        if oldSurvives || newSurvives {
          // Prefer the old side: under a pinned base it is an identity map.
          let pick = oldSurvives ? old! : new!
          let target = current.rows[pick.row]
          let oldAgrees = row.oldLine == nil || (old.map { $0.row == pick.row && $0.isExact } ?? false)
          let newAgrees = row.newLine == nil || (new.map { $0.row == pick.row && $0.isExact } ?? false)
          let sameShape =
            target.kind == row.kind && (target.oldLine == nil) == (row.oldLine == nil)
            && (target.newLine == nil) == (row.newLine == nil)
          fates[index] = oldAgrees && newAgrees && sameShape ? .same(pick.row) : .changed(pick.row)
        } else if let replaced = new ?? old {
          // Changed in place: the row that now shows the replacement.
          fates[index] = .changed(replaced.row)
        }
      }
    }

    // Gone rows record their nearest surviving neighbours.
    var before = [Int?](repeating: nil, count: fates.count)
    var lastSeen: Int?
    for index in fates.indices {
      if let row = fates[index].row { lastSeen = row } else { before[index] = lastSeen }
    }
    var nextSeen: Int?
    for index in fates.indices.reversed() {
      if let row = fates[index].row { nextSeen = row } else { fates[index] = .gone(before: before[index], after: nextSeen) }
    }

    // Rows that are the same keep their ids. A second previous row claiming the same current row is changed.
    var document = current
    var claimed = [Bool](repeating: false, count: document.rows.count)
    for index in fates.indices {
      guard case let .same(target) = fates[index] else { continue }
      if claimed[target] {
        fates[index] = .changed(target)
      } else {
        claimed[target] = true
        document.rows[target].id = previous.rows[index].id
      }
    }

    let mapping = RowMapping(
      fromGeneration: previous.generation, toGeneration: current.generation, fates: fates, oldLinks: oldLinks,
      newLinks: newLinks)
    return DocumentUpdate(document: document, mapping: mapping)
  }

  /// Links each previous file side to a current one: by path, then for new sides that vanished, by content
  /// similarity to new sides that appeared, at git's default threshold of 50%.
  static func links(
    previous: DiffDocument,
    current: DiffDocument,
    content: ContentLoader
  ) async throws -> ([FileLink?], [FileLink?]) {
    var currentByOldPath: [String: Int] = [:]
    var currentByNewPath: [String: Int] = [:]
    for (index, file) in current.files.enumerated() {
      if let path = file.old?.path { currentByOldPath[path] = index }
      if let path = file.new?.path { currentByNewPath[path] = index }
    }
    let previousNewPaths = Set(previous.files.compactMap(\.new?.path))

    var oldLinks = [FileLink?](repeating: nil, count: previous.files.count)
    var newLinks = [FileLink?](repeating: nil, count: previous.files.count)
    var vanished: [Int] = []
    for (index, file) in previous.files.enumerated() {
      if let path = file.old?.path, let target = currentByOldPath[path] {
        oldLinks[index] = FileLink(
          file: target, map: try await map(previous, index, current, target, .old, content), renamed: false)
      }
      if let path = file.new?.path {
        if let target = currentByNewPath[path] {
          newLinks[index] = FileLink(
            file: target, map: try await map(previous, index, current, target, .new, content), renamed: false)
        } else if file.isText {
          vanished.append(index)
        }
      }
    }

    let appeared = current.files.indices.filter {
      current.files[$0].isText && current.files[$0].new.map { !previousNewPaths.contains($0.path) } ?? false
    }
    if !vanished.isEmpty, !appeared.isEmpty, vanished.count * appeared.count <= 250_000 {
      var hashes: [Int: LineHashes] = [:]
      for index in appeared {
        if let text = try await content(current, index, .new) { hashes[index] = LineHashes(text) }
      }
      var scored: [(score: Double, previous: Int, current: Int, hashes: LineHashes)] = []
      for index in vanished {
        guard let text = try await content(previous, index, .new) else { continue }
        let before = LineHashes(text)
        for target in appeared {
          guard let after = hashes[target] else { continue }
          let score = similarity(before, after)
          if score >= 0.5 { scored.append((score, index, target, before)) }
        }
      }
      var usedPrevious = Set<Int>()
      var usedCurrent = Set<Int>()
      for candidate in scored.sorted(by: { $0.score > $1.score })
      where !usedPrevious.contains(candidate.previous) && !usedCurrent.contains(candidate.current) {
        usedPrevious.insert(candidate.previous)
        usedCurrent.insert(candidate.current)
        guard let after = hashes[candidate.current] else { continue }
        newLinks[candidate.previous] = FileLink(
          file: candidate.current, map: LineMap(from: candidate.hashes, to: after), renamed: true)
      }
    }
    return (oldLinks, newLinks)
  }

  private static func map(
    _ previous: DiffDocument, _ previousFile: Int,
    _ current: DiffDocument, _ currentFile: Int,
    _ side: DiffSide,
    _ content: ContentLoader
  ) async throws -> LineMap? {
    let before = previous.files[previousFile]
    let after = current.files[currentFile]
    guard before.isText, after.isText, let beforeSide = before.side(side), let afterSide = after.side(side),
      let beforeBlob = beforeSide.blob, let afterBlob = afterSide.blob
    else { return nil }
    if beforeBlob == afterBlob { return .identity(lineCount: beforeSide.lineCount) }
    guard let beforeText = try await content(previous, previousFile, side),
      let afterText = try await content(current, currentFile, side)
    else { return nil }
    return LineMap(from: beforeText, to: afterText)
  }

  /// The share of lines, ignoring whitespace, that two versions have in common.
  static func similarity(_ a: LineHashes, _ b: LineHashes) -> Double {
    let total = max(a.count, b.count)
    guard total > 0 else { return 1 }
    var counts: [UInt64: Int32] = [:]
    counts.reserveCapacity(a.count)
    for hash in a.normalized { counts[hash, default: 0] += 1 }
    var common = 0
    for hash in b.normalized {
      if let count = counts[hash], count > 0 {
        counts[hash] = count - 1
        common += 1
      }
    }
    return Double(common) / Double(total)
  }

  /// For each current file side, the row that shows or hides each line. Built only for files that are needed.
  struct RowIndex {
    let document: DiffDocument
    private var built: [Int: [Int32]] = [:]

    init(document: DiffDocument) {
      self.document = document
    }

    struct Hit {
      var row: Int
      var destination: LineMap.Destination
      var isExact: Bool { if case .exact = destination { true } else { false } }
    }

    /// Where a previous line went and the current row that shows it. A replaced line gives the row of its
    /// positional guess. A deleted line gives nothing.
    mutating func row(for line: Int?, link: FileLink?, side: DiffSide) -> Hit? {
      guard let line, let link, let map = link.map else { return nil }
      let destination = map.destination(of: line)
      let target: Int
      switch destination {
      case let .exact(found), let .whitespace(found), let .replaced(found, _): target = found
      case .deleted: return nil
      }
      let rows = index(file: link.file, side: side)
      guard target < rows.count, rows[target] >= 0 else { return nil }
      return Hit(row: Int(rows[target]), destination: destination)
    }

    private mutating func index(file: Int, side: DiffSide) -> [Int32] {
      let key = file * 2 + (side == .old ? 0 : 1)
      if let rows = built[key] { return rows }
      let entry = document.files[file]
      var rows = [Int32](repeating: -1, count: (entry.side(side)?.lineCount ?? 0) + 1)
      for index in entry.rows {
        let row = document.rows[index]
        switch row.kind {
        case .context, .change:
          if let line = row.line(on: side), line < rows.count { rows[line] = Int32(index) }
        case .collapsed:
          let hidden = document.hiddenLines(collapsedRow: index)
          if let range = side == .old ? hidden.old : hidden.new {
            for line in range where line < rows.count { rows[line] = Int32(index) }
          }
        case .fileHeader, .notice:
          break
        }
      }
      built[key] = rows
      return rows
    }
  }
}

extension DiffFile {
  var isText: Bool {
    if case .text = content { true } else { false }
  }
}

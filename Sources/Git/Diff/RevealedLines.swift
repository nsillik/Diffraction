import Foundation

/// Showing unchanged lines that a collapsed row hides (see docs/diff-model.md, "Expanded context").
///
/// The reader's choice is kept in the document as old-side line numbers per file. Revealing lays those lines
/// out again as context rows, splitting collapsed rows around them. A refresh carries the lines through the
/// old side's line map, and a reload carries them by path.
extension DiffDocument {
  /// A region of unchanged lines shorter than this is shown, not collapsed. A collapsed row is about as tall
  /// as one and a half lines, so hiding fewer lines saves little and costs a click.
  public static let shortestCollapsedRegion = 4

  /// This document with more unchanged lines shown, as old-side line numbers by file index.
  ///
  /// Rows outside the files that change keep their ids, and the new rows get fresh ids from
  /// ``nextRowID``. A part of a region left hidden that is shorter than ``shortestCollapsedRegion`` is
  /// shown too. The generation is unchanged; the caller decides whether this counts as a new document.
  public func revealing(_ lines: [Int: [Range<Int>]]) -> DiffDocument {
    var merged = revealedLines
    var changedFiles = Set<Int>()
    for (fileIndex, ranges) in lines where files.indices.contains(fileIndex) {
      guard let old = files[fileIndex].old, files[fileIndex].new != nil else { continue }
      let valid = LineRanges.clamped(ranges, to: 1..<(old.lineCount + 1))
      let union = LineRanges.union(merged[fileIndex] ?? [], valid)
      guard union != (merged[fileIndex] ?? []) else { continue }
      merged[fileIndex] = union
      changedFiles.insert(fileIndex)
    }
    guard !changedFiles.isEmpty else { return self }

    var result = self
    result.revealedLines = merged
    var newRows: [DiffRow] = []
    newRows.reserveCapacity(rows.count)
    var nextID = nextRowID
    for (fileIndex, file) in files.enumerated() {
      let start = newRows.count
      guard changedFiles.contains(fileIndex), let revealed = merged[fileIndex] else {
        newRows.append(contentsOf: rows[file.rows])
        let shift = start - file.rows.lowerBound
        result.files[fileIndex].rows = file.rows.lowerBound + shift..<file.rows.upperBound + shift
        if case let .text(hunks) = file.content {
          result.files[fileIndex].content = .text(
            hunks: hunks.map { hunk in
              var hunk = hunk
              hunk.rows = hunk.rows.lowerBound + shift..<hunk.rows.upperBound + shift
              return hunk
            })
        }
        continue
      }
      // Where each kept row of this file went, for moving the hunks' row ranges.
      var moved: [Int: Int] = [:]
      for index in file.rows {
        let row = rows[index]
        guard row.kind == .collapsed, let hidden = hiddenLines(collapsedRow: index).old,
          let newStart = hiddenLines(collapsedRow: index).new?.lowerBound,
          LineRanges.intersects(revealed, hidden.lowerBound..<(hidden.upperBound + 1))
        else {
          moved[index] = newRows.count
          newRows.append(row)
          continue
        }
        let offset = newStart - hidden.lowerBound
        for piece in Self.pieces(of: hidden.lowerBound..<(hidden.upperBound + 1), revealed: revealed) {
          if piece.shown {
            for line in piece.lines {
              newRows.append(DiffRow(id: nextID, kind: .context, fileIndex: fileIndex, oldLine: line, newLine: line + offset))
              nextID = nextID.next
            }
          } else {
            newRows.append(
              DiffRow(
                id: nextID, kind: .collapsed, fileIndex: fileIndex, oldLine: piece.lines.lowerBound,
                newLine: piece.lines.lowerBound + offset))
            nextID = nextID.next
          }
        }
      }
      result.files[fileIndex].rows = start..<newRows.count
      if case let .text(hunks) = file.content {
        result.files[fileIndex].content = .text(
          hunks: hunks.map { hunk in
            var hunk = hunk
            if let first = moved[hunk.rows.lowerBound], let last = moved[hunk.rows.upperBound - 1] {
              hunk.rows = first..<(last + 1)
            }
            return hunk
          })
      }
    }
    result.rows = newRows
    result.nextRowID = nextID
    return result
  }

  /// A hidden region split into the parts the reader revealed and the parts still hidden. A hidden part
  /// shorter than ``shortestCollapsedRegion`` is shown.
  static func pieces(of region: Range<Int>, revealed: [Range<Int>]) -> [(lines: Range<Int>, shown: Bool)] {
    var pieces: [(lines: Range<Int>, shown: Bool)] = []
    func append(_ lines: Range<Int>, shown: Bool) {
      guard !lines.isEmpty else { return }
      let shown = shown || lines.count < shortestCollapsedRegion
      if let last = pieces.last, last.shown == shown, last.lines.upperBound == lines.lowerBound {
        pieces[pieces.count - 1].lines = last.lines.lowerBound..<lines.upperBound
      } else {
        pieces.append((lines, shown))
      }
    }
    var line = region.lowerBound
    for range in revealed where range.upperBound > region.lowerBound && range.lowerBound < region.upperBound {
      let shown = max(range.lowerBound, region.lowerBound)..<min(range.upperBound, region.upperBound)
      append(line..<shown.lowerBound, shown: false)
      append(shown, shown: true)
      line = shown.upperBound
    }
    append(line..<region.upperBound, shown: false)
    return pieces
  }

  /// This document with the lines another document of the same comparison revealed, matched by path and
  /// line number. For a reload, which has no line maps.
  public func carryingRevealedLines(from previous: DiffDocument) -> DiffDocument {
    guard !previous.revealedLines.isEmpty else { return self }
    let byPath = Dictionary(files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
    var lines: [Int: [Range<Int>]] = [:]
    for (fileIndex, ranges) in previous.revealedLines where previous.files.indices.contains(fileIndex) {
      guard let target = byPath[previous.files[fileIndex].path] else { continue }
      lines[target] = LineRanges.union(lines[target] ?? [], ranges)
    }
    return revealing(lines)
  }

  /// This document with the lines the previous document revealed, carried through the old sides' line maps.
  /// A line that the map loses, or that changed, is no longer revealed.
  func carryingRevealedLines(from previous: DiffDocument, oldLinks: [FileLink?]) -> DiffDocument {
    guard !previous.revealedLines.isEmpty else { return self }
    var lines: [Int: [Range<Int>]] = [:]
    for (fileIndex, ranges) in previous.revealedLines where oldLinks.indices.contains(fileIndex) {
      guard let link = oldLinks[fileIndex], let map = link.map else { continue }
      var carried: [Int] = []
      for range in ranges {
        for line in range {
          switch map.destination(of: line) {
          case let .exact(target), let .whitespace(target): carried.append(target)
          case .replaced, .deleted: continue
          }
        }
      }
      lines[link.file] = LineRanges.union(lines[link.file] ?? [], LineRanges.ranges(of: carried))
    }
    return revealing(lines)
  }
}

/// Sorted line ranges that neither overlap nor touch.
enum LineRanges {
  static func union(_ a: [Range<Int>], _ b: [Range<Int>]) -> [Range<Int>] {
    let all = (a + b).filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
    var result: [Range<Int>] = []
    for range in all {
      if let last = result.last, range.lowerBound <= last.upperBound {
        result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
      } else {
        result.append(range)
      }
    }
    return result
  }

  static func clamped(_ ranges: [Range<Int>], to bounds: Range<Int>) -> [Range<Int>] {
    ranges.compactMap { range in
      let clamped = max(range.lowerBound, bounds.lowerBound)..<min(max(range.upperBound, bounds.lowerBound), bounds.upperBound)
      return clamped.isEmpty ? nil : clamped
    }
  }

  static func intersects(_ ranges: [Range<Int>], _ region: Range<Int>) -> Bool {
    ranges.contains { $0.overlaps(region) }
  }

  /// Ranges covering a list of lines, in any order.
  static func ranges(of lines: [Int]) -> [Range<Int>] {
    var result: [Range<Int>] = []
    for line in lines.sorted() {
      if let last = result.last, line <= last.upperBound {
        result[result.count - 1] = last.lowerBound..<max(last.upperBound, line + 1)
      } else {
        result.append(line..<(line + 1))
      }
    }
    return result
  }
}

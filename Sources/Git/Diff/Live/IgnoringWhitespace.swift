import Foundation

/// A patch's hunks with whitespace changes left out, worked out from the patch itself (see
/// docs/diff-model.md, "Ignoring whitespace").
///
/// Running `git diff -w` as a second command would read each working-tree file a second time, and an agent's
/// write between the two reads gives hunks of one version with line counts of another. Git's `index` line
/// cannot catch that, because git hashes a file and reads its content separately. So the hunks come from
/// the one patch the document is built from.
///
/// Within each change block, a run of removed lines and the run of added lines after it, lines that are
/// equal once spaces, tabs, carriage returns, vertical tabs, and form feeds are dropped are paired as a
/// longest common subsequence, and become unchanged. Hunks are then formed again with three lines of
/// context, as git forms them. This matches `git diff -w` except where git would pair lines across two
/// change blocks, which needs lines that moved as well as changed whitespace, or picks a different one of
/// two lines that are equal without whitespace.
nonisolated enum IgnoringWhitespace {
  /// Lines of context around a change, as git prints them.
  static let context = 3
  /// A change block larger than this many line pairs pairs only its common prefix and suffix.
  static let maximumComparisons = 250_000

  struct Entry: Equatable {
    var kind: DiffDocumentBuilder.PatchLine
    var old: Int?
    var new: Int?
  }

  static func hunks(of patch: FilePatch) -> [DiffDocumentBuilder.PatchHunk] {
    // A type change's patch is two sections, a deletion and an addition, and has nothing to pair.
    guard !patch.typeChanged, !patch.hunks.isEmpty, let texts = lineTexts(patch) else { return patch.hunks }
    var result: [DiffDocumentBuilder.PatchHunk] = []
    var textIndex = 0
    for hunk in patch.hunks {
      let hunkTexts = texts[textIndex..<(textIndex + hunk.lines.count)]
      textIndex += hunk.lines.count
      let entries = pairing(hunk, texts: Array(hunkTexts))
      result += reformed(entries, oldStart: Hunk.lines(start: hunk.oldStart, count: hunk.oldCount).lowerBound,
        newStart: Hunk.lines(start: hunk.newStart, count: hunk.newCount).lowerBound, heading: hunk.heading)
    }
    return result
  }

  /// Each hunk line's text without whitespace, in order, or nil when the patch text does not match its hunks.
  ///
  /// Each body is walked by its hunk's line count, as `PatchParser` walks it. With `diff.suppressBlankEmpty`,
  /// git prints a blank context line as an empty line, which is context with empty text.
  static func lineTexts(_ patch: FilePatch) -> [[UInt8]]? {
    var texts: [[UInt8]] = []
    var lines = patch.hunkBytes.split(separator: 0x0A, omittingEmptySubsequences: false)[...]
    for hunk in patch.hunks {
      // The header.
      guard let header = lines.popFirst(), header.first == UInt8(ascii: "@") else { return nil }
      var remaining = hunk.lines.count
      while remaining > 0 {
        guard let line = lines.popFirst() else { return nil }
        guard let first = line.first else {
          texts.append([])
          remaining -= 1
          continue
        }
        switch first {
        case UInt8(ascii: " "), UInt8(ascii: "-"), UInt8(ascii: "+"):
          texts.append(line.dropFirst().filter { !isWhitespace($0) })
          remaining -= 1
        case UInt8(ascii: "\\"):
          // "\ No newline at end of file".
          continue
        default:
          return nil
        }
      }
      // A marker after the hunk's last line.
      while let next = lines.first, next.first == UInt8(ascii: "\\") { lines.removeFirst() }
    }
    return texts
  }

  static func isWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0B || byte == 0x0C
  }

  /// A hunk's lines with each change block's whitespace-equal lines turned into unchanged lines.
  static func pairing(_ hunk: DiffDocumentBuilder.PatchHunk, texts: [[UInt8]]) -> [Entry] {
    var entries: [Entry] = []
    var old = Hunk.lines(start: hunk.oldStart, count: hunk.oldCount).lowerBound
    var new = Hunk.lines(start: hunk.newStart, count: hunk.newCount).lowerBound
    let lines = hunk.lines
    var index = 0
    while index < lines.count {
      if lines[index] == .context {
        entries.append(Entry(kind: .context, old: old, new: new))
        old += 1
        new += 1
        index += 1
        continue
      }
      var removed: [Int] = []
      while index < lines.count, lines[index] == .removed {
        removed.append(index)
        index += 1
      }
      var added: [Int] = []
      while index < lines.count, lines[index] == .added {
        added.append(index)
        index += 1
      }
      for step in align(removed.map { texts[$0] }, added.map { texts[$0] }) {
        switch step {
        case .removed:
          entries.append(Entry(kind: .removed, old: old, new: nil))
          old += 1
        case .added:
          entries.append(Entry(kind: .added, old: nil, new: new))
          new += 1
        case .same:
          entries.append(Entry(kind: .context, old: old, new: new))
          old += 1
          new += 1
        }
      }
    }
    return entries
  }

  enum Step: Equatable {
    case removed
    case added
    case same
  }

  /// A change block in order: removed lines, added lines, and pairs that are equal without whitespace.
  static func align(_ removed: [[UInt8]], _ added: [[UInt8]]) -> [Step] {
    var prefix = 0
    while prefix < removed.count, prefix < added.count, removed[prefix] == added[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < removed.count - prefix, suffix < added.count - prefix,
      removed[removed.count - 1 - suffix] == added[added.count - 1 - suffix]
    {
      suffix += 1
    }
    let oldMiddle = Array(removed[prefix..<(removed.count - suffix)])
    let newMiddle = Array(added[prefix..<(added.count - suffix)])
    var middle: [Step] = []
    if oldMiddle.isEmpty || newMiddle.isEmpty || oldMiddle.count * newMiddle.count > maximumComparisons {
      middle = Array(repeating: .removed, count: oldMiddle.count) + Array(repeating: .added, count: newMiddle.count)
    } else {
      let rows = oldMiddle.count
      let columns = newMiddle.count
      var lengths = [Int32](repeating: 0, count: (rows + 1) * (columns + 1))
      for i in stride(from: rows - 1, through: 0, by: -1) {
        for j in stride(from: columns - 1, through: 0, by: -1) {
          lengths[i * (columns + 1) + j] =
            oldMiddle[i] == newMiddle[j]
            ? lengths[(i + 1) * (columns + 1) + j + 1] + 1
            : max(lengths[(i + 1) * (columns + 1) + j], lengths[i * (columns + 1) + j + 1])
        }
      }
      var i = 0
      var j = 0
      while i < rows || j < columns {
        if i < rows, j < columns, oldMiddle[i] == newMiddle[j] {
          middle.append(.same)
          i += 1
          j += 1
        } else if j == columns || (i < rows && lengths[(i + 1) * (columns + 1) + j] >= lengths[i * (columns + 1) + j + 1]) {
          middle.append(.removed)
          i += 1
        } else {
          middle.append(.added)
          j += 1
        }
      }
    }
    return Array(repeating: .same, count: prefix) + middle + Array(repeating: .same, count: suffix)
  }

  /// Hunks formed again from one original hunk's lines: each change with up to three lines of context on
  /// each side, and changes closer than twice that sharing a hunk. A hunk left with no change is dropped.
  static func reformed(
    _ entries: [Entry], oldStart: Int, newStart: Int, heading: String
  ) -> [DiffDocumentBuilder.PatchHunk] {
    let changes = entries.indices.filter { entries[$0].kind != .context }
    guard !changes.isEmpty else { return [] }
    // Ranges of entries, one per new hunk.
    var spans: [ClosedRange<Int>] = []
    var start = max(0, changes[0] - context)
    var last = changes[0]
    for change in changes.dropFirst() {
      if change - last - 1 > context * 2 {
        spans.append(start...min(entries.count - 1, last + context))
        start = change - context
      }
      last = change
    }
    spans.append(start...min(entries.count - 1, last + context))

    // The next old and new line before each entry, for hunks with no lines on a side.
    var nextOld = [Int](repeating: oldStart, count: entries.count)
    var nextNew = [Int](repeating: newStart, count: entries.count)
    var old = oldStart
    var new = newStart
    for (index, entry) in entries.enumerated() {
      nextOld[index] = old
      nextNew[index] = new
      if entry.old != nil { old += 1 }
      if entry.new != nil { new += 1 }
    }
    return spans.map { span in
      let lines = entries[span]
      let oldCount = lines.count { $0.old != nil }
      let newCount = lines.count { $0.new != nil }
      let firstOld = nextOld[span.lowerBound]
      let firstNew = nextNew[span.lowerBound]
      return DiffDocumentBuilder.PatchHunk(
        oldStart: oldCount == 0 ? firstOld - 1 : firstOld, oldCount: oldCount,
        newStart: newCount == 0 ? firstNew - 1 : firstNew, newCount: newCount,
        heading: span.lowerBound == 0 ? heading : "", lines: lines.map(\.kind))
    }
  }
}

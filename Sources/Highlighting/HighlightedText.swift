/// One coloured run within a line. Offsets are UTF-16 code units from the start of the line, which is
/// what Core Text and `NSAttributedString` index by.
public struct StyleRun: Hashable, Sendable {
  public var start: UInt32
  public var length: UInt32
  public var style: HighlightStyle

  public init(start: UInt32, length: UInt32, style: HighlightStyle) {
    self.start = start
    self.length = length
    self.style = style
  }

  public var end: UInt32 { start + length }
}

/// The colour runs of every line of one version of one file.
///
/// Immutable and Sendable: a worker builds it and the main actor reads it as rows are drawn. All runs sit
/// in one flat array, sorted by line and then offset, with a prefix array giving each line's first run.
/// Looking up a line is two array reads.
///
/// Line numbers are 1-based, as in ``Git/FileContent``. Text between runs is uncoloured.
public struct HighlightedText: Hashable, Sendable {
  public let lineCount: Int
  /// Line `n`'s runs are `runs[lineRunStart[n - 1] ..< lineRunStart[n]]`. The count is `lineCount + 1`.
  @usableFromInline let lineRunStart: [UInt32]
  @usableFromInline let runs: [StyleRun]

  /// Builds from each line's runs, in line order. Runs within a line must be sorted and must not overlap.
  public init(lines: [[StyleRun]]) {
    var lineRunStart: [UInt32] = [0]
    lineRunStart.reserveCapacity(lines.count + 1)
    var runs: [StyleRun] = []
    runs.reserveCapacity(lines.reduce(0) { $0 + $1.count })
    for line in lines {
      runs += line
      lineRunStart.append(UInt32(runs.count))
    }
    self.init(lineCount: lines.count, lineRunStart: lineRunStart, runs: runs)
  }

  /// Builds from the flat layout directly. The highlighter uses this to avoid an array per line.
  public init(lineCount: Int, lineRunStart: [UInt32], runs: [StyleRun]) {
    precondition(lineRunStart.count == lineCount + 1, "lineRunStart needs one entry per line plus one")
    self.lineCount = lineCount
    self.lineRunStart = lineRunStart
    self.runs = runs
  }

  /// Every line uncoloured. Used for unsupported languages, time-outs, and failures.
  public static func plain(lineCount: Int) -> HighlightedText {
    HighlightedText(lineCount: lineCount, lineRunStart: Array(repeating: 0, count: lineCount + 1), runs: [])
  }

  /// A line's runs. Lines outside the file have none.
  @inlinable
  public func runs(line: Int) -> ArraySlice<StyleRun> {
    guard line >= 1, line <= lineCount else { return [] }
    return runs[Int(lineRunStart[line - 1])..<Int(lineRunStart[line])]
  }

  /// The runs that overlap a UTF-16 range of a line, for drawing part of a very long line.
  public func runs(line: Int, overlapping range: Range<Int>) -> ArraySlice<StyleRun> {
    let all = runs(line: line)
    var low = all.startIndex
    var high = all.endIndex
    while low < high {
      let middle = (low + high) / 2
      if Int(all[middle].end) <= range.lowerBound { low = middle + 1 } else { high = middle }
    }
    var end = low
    while end < all.endIndex, Int(all[end].start) < range.upperBound { end += 1 }
    return all[low..<end]
  }

  public var runCount: Int { runs.count }

  /// Heap bytes held, for the cache's budget.
  public var memoryBytes: Int {
    lineRunStart.capacity * MemoryLayout<UInt32>.stride + runs.capacity * MemoryLayout<StyleRun>.stride
  }
}

/// The fixed set of styles the diff view colours.
///
/// The highlighter maps every grammar's capture names onto these, so the view and the theme never see raw
/// capture names. `none` means no capture. `plain` means explicitly default text, which hides an outer capture.
public enum HighlightStyle: UInt8, Hashable, Sendable, CaseIterable {
  case none = 0
  case plain
  case comment
  case keyword
  case `operator`
  case punctuation
  case string
  case stringEscape
  case stringSpecial
  case number
  case constant
  case constantBuiltin
  case function
  case functionBuiltin
  case type
  case typeBuiltin
  case variable
  case variableBuiltin
  case parameter
  case property
  case attribute
  case tag
  case label
  case namespace
  case constructor
  case embedded
  case heading
  case emphasis
  case strong
  case link
  case raw
  case listMarker
  case quote
  case inserted
  case deleted
  case error
}

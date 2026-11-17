import Foundation

/// Builds a ``DiffDocument`` file by file, laying out side-by-side rows from each file's hunks.
///
/// Within a hunk, a run of removed lines followed by a run of added lines is paired row by row, and the
/// shorter run gets filler. Unchanged lines between hunks, and after the last one, become one collapsed
/// row each, unless there are fewer than ``DiffDocument/shortestCollapsedRegion`` of them, which are shown as
/// context rows instead. Runs off the main actor.
public struct DiffDocumentBuilder: Sendable {
  public var comparison: ResolvedComparison
  public var generation: Int
  private var files: [DiffFile] = []
  private var rows: [DiffRow] = []
  private var nextRowID: RowID

  public init(comparison: ResolvedComparison, generation: Int = 0, firstRowID: RowID = RowID(0)) {
    self.comparison = comparison
    self.generation = generation
    self.nextRowID = firstRowID
  }

  /// Reserves room for a diff of about this many lines.
  public mutating func reserveCapacity(lines: Int, files: Int) {
    rows.reserveCapacity(lines + files * 3)
    self.files.reserveCapacity(files)
  }

  /// A hunk as parsed from a patch: its header and the kind of each line, in patch order.
  public struct PatchHunk: Hashable, Sendable {
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    public var heading: String
    public var lines: [PatchLine]

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, heading: String = "", lines: [PatchLine]) {
      self.oldStart = oldStart
      self.oldCount = oldCount
      self.newStart = newStart
      self.newCount = newCount
      self.heading = heading
      self.lines = lines
    }
  }

  public enum PatchLine: UInt8, Hashable, Sendable {
    case context
    case removed
    case added
  }

  /// Appends a text file. Each side's ``FileSide/lineCount`` must be the file's full line count.
  public mutating func appendTextFile(
    status: ChangedFile.Status,
    old: FileSide?,
    new: FileSide?,
    hunks patchHunks: [PatchHunk],
    patch: PatchText? = nil
  ) {
    let fileIndex = files.count
    let firstRow = rows.count
    appendRow(.fileHeader, fileIndex: fileIndex)

    var hunks: [Hunk] = []
    hunks.reserveCapacity(patchHunks.count)
    // The next line on each side not yet shown or hidden.
    var nextOld = 1
    var nextNew = 1
    let hasBothSides = old != nil && new != nil

    for patchHunk in patchHunks {
      let oldLines = Hunk.lines(start: patchHunk.oldStart, count: patchHunk.oldCount)
      let newLines = Hunk.lines(start: patchHunk.newStart, count: patchHunk.newCount)
      if hasBothSides, oldLines.lowerBound > nextOld {
        appendUnchanged(fileIndex: fileIndex, old: nextOld, new: nextNew, count: oldLines.lowerBound - nextOld)
      }

      let hunkStart = rows.count
      var oldLine = oldLines.lowerBound
      var newLine = newLines.lowerBound
      var index = patchHunk.lines.startIndex
      let lines = patchHunk.lines
      while index < lines.endIndex {
        if lines[index] == .context {
          appendRow(.context, fileIndex: fileIndex, oldLine: oldLine, newLine: newLine)
          oldLine += 1
          newLine += 1
          index += 1
          continue
        }
        var removed = 0
        var added = 0
        while index < lines.endIndex, lines[index] == .removed {
          removed += 1
          index += 1
        }
        while index < lines.endIndex, lines[index] == .added {
          added += 1
          index += 1
        }
        for offset in 0..<max(removed, added) {
          appendRow(
            .change, fileIndex: fileIndex,
            oldLine: offset < removed ? oldLine + offset : nil,
            newLine: offset < added ? newLine + offset : nil)
        }
        oldLine += removed
        newLine += added
      }
      hunks.append(
        Hunk(
          oldStart: patchHunk.oldStart, oldCount: patchHunk.oldCount, newStart: patchHunk.newStart,
          newCount: patchHunk.newCount, heading: patchHunk.heading, rows: hunkStart..<rows.count))
      nextOld = oldLines.upperBound
      nextNew = newLines.upperBound
    }

    if hasBothSides, let old, old.lineCount >= nextOld {
      appendUnchanged(fileIndex: fileIndex, old: nextOld, new: nextNew, count: old.lineCount + 1 - nextOld)
    }

    files.append(
      DiffFile(
        status: status, old: old, new: new, content: .text(hunks: hunks), rows: firstRow..<rows.count, patch: patch))
  }

  /// Appends a file shown without text rows: a header and a notice.
  public mutating func appendFile(status: ChangedFile.Status, old: FileSide?, new: FileSide?, content: DiffFile.Content) {
    if case let .text(hunks) = content {
      preconditionFailure("Use appendTextFile for text, not \(hunks.count) built hunks")
    }
    let fileIndex = files.count
    let firstRow = rows.count
    appendRow(.fileHeader, fileIndex: fileIndex)
    appendRow(.notice, fileIndex: fileIndex)
    files.append(DiffFile(status: status, old: old, new: new, content: content, rows: firstRow..<rows.count))
  }

  public func build() -> DiffDocument {
    DiffDocument(comparison: comparison, generation: generation, files: files, rows: rows, nextRowID: nextRowID)
  }

  /// A region of unchanged lines outside the hunks: one collapsed row, or context rows when it is short.
  private mutating func appendUnchanged(fileIndex: Int, old: Int, new: Int, count: Int) {
    guard count < DiffDocument.shortestCollapsedRegion else {
      appendRow(.collapsed, fileIndex: fileIndex, oldLine: old, newLine: new)
      return
    }
    for offset in 0..<count {
      appendRow(.context, fileIndex: fileIndex, oldLine: old + offset, newLine: new + offset)
    }
  }

  private mutating func appendRow(_ kind: DiffRow.Kind, fileIndex: Int, oldLine: Int? = nil, newLine: Int? = nil) {
    rows.append(DiffRow(id: nextRowID, kind: kind, fileIndex: fileIndex, oldLine: oldLine, newLine: newLine))
    nextRowID = nextRowID.next
  }
}

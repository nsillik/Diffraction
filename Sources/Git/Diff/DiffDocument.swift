import Foundation

/// One comparison as a continuous list of side-by-side rows, with the files they belong to.
///
/// The Git module builds documents off the main actor with ``DiffDocumentBuilder``. The window's model
/// holds the current one on the main actor, and the diff view reads its rows. A document never changes
/// after it is built: a refresh builds a new one. See docs/diff-model.md.
public struct DiffDocument: Sendable {
  public var comparison: ResolvedComparison
  /// Increases with each refresh of the same window. A row mapping built from an older generation is never
  /// applied (see docs/tech-stack.md, "Row identity and live refresh").
  public var generation: Int
  public var files: [DiffFile]
  /// Every row of every file, in display order.
  public var rows: [DiffRow]
  /// The next unused row id. A refresh continues from here, so new rows never reuse an old id.
  public var nextRowID: RowID
  /// Unchanged lines the reader chose to show, by file index: old-side line numbers, as sorted ranges that
  /// neither overlap nor touch. They show as context rows wherever a collapsed row would hide them (see
  /// ``revealing(_:)``), and a refresh carries them to the next document through the old side's line map.
  public var revealedLines: [Int: [Range<Int>]]
  /// Whether whitespace changes were left out, as `git diff -w` leaves them out. Lines that differ only in
  /// whitespace then show as unchanged.
  public var ignoresWhitespace: Bool
  /// How change rows pair lines: side by side, or unified (see ``laidOut(_:)``). Builders make side-by-side
  /// documents, and a refresh or reload lays the next document out like the one before.
  public var layout: Layout = .sideBySide

  public init(
    comparison: ResolvedComparison,
    generation: Int,
    files: [DiffFile],
    rows: [DiffRow],
    nextRowID: RowID,
    revealedLines: [Int: [Range<Int>]] = [:],
    ignoresWhitespace: Bool = false
  ) {
    self.comparison = comparison
    self.generation = generation
    self.files = files
    self.rows = rows
    self.nextRowID = nextRowID
    self.revealedLines = revealedLines
    self.ignoresWhitespace = ignoresWhitespace
  }

  public func file(of row: DiffRow) -> DiffFile { files[row.fileIndex] }

  /// The lines a collapsed row hides on each side. Unchanged regions hide the same number on both sides.
  ///
  /// A region ends at the next row that shows an old-side line, which is the next hunk or a line the reader
  /// revealed, or else at the end of the file.
  public func hiddenLines(collapsedRow index: Int) -> (old: ClosedRange<Int>?, new: ClosedRange<Int>?) {
    let row = rows[index]
    precondition(row.kind == .collapsed, "Row \(index) is not collapsed")
    let file = files[row.fileIndex]
    let start = row.oldLine ?? 1
    let end: Int
    if index + 1 < file.rows.upperBound, let next = rows[index + 1].oldLine,
      rows[index + 1].kind == .context || rows[index + 1].kind == .change
    {
      end = next
    } else if let next = file.hunks.first(where: { $0.rows.lowerBound > index }) {
      end = next.oldLines.lowerBound
    } else {
      end = (file.old?.lineCount ?? 0) + 1
    }
    let count = end - start
    func range(_ start: Int?) -> ClosedRange<Int>? {
      guard let start, count > 0 else { return nil }
      return start...(start + count - 1)
    }
    return (range(row.oldLine), range(row.newLine))
  }

  /// The row that shows a line, or the collapsed row that hides it.
  ///
  /// This scans the file's rows. It suits occasional jumps, such as opening a URL with a line; the refresh
  /// mapping keeps its own index.
  public func rowIndex(fileIndex: Int, side: DiffSide, line: Int) -> Int? {
    for index in files[fileIndex].rows {
      let row = rows[index]
      switch row.kind {
      case .context, .change:
        if row.line(on: side) == line { return index }
      case .collapsed:
        let hidden = hiddenLines(collapsedRow: index)
        if (side == .old ? hidden.old : hidden.new)?.contains(line) == true { return index }
      case .fileHeader, .notice:
        continue
      }
    }
    return nil
  }

  /// The number of rows that show diff lines, which is how diff size is measured.
  public var lineRowCount: Int { rows.count { $0.kind == .context || $0.kind == .change } }
}

/// One side of a comparison.
public enum DiffSide: UInt8, Hashable, Sendable, CaseIterable {
  case old
  case new
}

/// A row's identity, stable across refreshes while the row shows the same lines.
///
/// The builder gives every row a fresh id. A refresh keeps the id of each row that the row mapping marks
/// as the same, and gives changed rows fresh ids so caches cannot serve stale text.
public struct RowID: Hashable, Sendable, Comparable {
  public var rawValue: UInt32

  public init(_ rawValue: UInt32) {
    self.rawValue = rawValue
  }

  public static func < (lhs: RowID, rhs: RowID) -> Bool { lhs.rawValue < rhs.rawValue }

  public var next: RowID { RowID(rawValue + 1) }
}

/// One display row. It shows at most one old-side line and one new-side line.
///
/// Rows are small, at 20 bytes, so a 100,000-line diff holds about 2 MB of rows. Text, colours, and
/// hidden-line counts are not stored: they come from the file's content, highlights, and hunks.
public struct DiffRow: Hashable, Sendable, Identifiable {
  public var id: RowID
  private var storedFile: Int32
  /// 0 means no line on that side.
  private var storedOld: Int32
  private var storedNew: Int32
  public var kind: Kind

  public enum Kind: UInt8, Hashable, Sendable {
    /// The file's header: path, status, and modes. The first row of every file.
    case fileHeader
    /// A file without text rows: binary, too large, a collapsed untracked directory, a submodule, or
    /// content that is not available locally. The file's ``DiffFile/content`` says which.
    case notice
    /// Unchanged lines hidden between hunks. The line numbers are the first hidden line on each side.
    case collapsed
    /// The same line on both sides.
    case context
    /// A removed line on the old side, an added line on the new side, or both. A side with no line is filler.
    case change
  }

  public init(id: RowID, kind: Kind, fileIndex: Int, oldLine: Int? = nil, newLine: Int? = nil) {
    self.id = id
    self.kind = kind
    self.storedFile = Int32(fileIndex)
    self.storedOld = Int32(oldLine ?? 0)
    self.storedNew = Int32(newLine ?? 0)
  }

  public var fileIndex: Int { Int(storedFile) }
  public var oldLine: Int? { storedOld == 0 ? nil : Int(storedOld) }
  public var newLine: Int? { storedNew == 0 ? nil : Int(storedNew) }

  public func line(on side: DiffSide) -> Int? {
    side == .old ? oldLine : newLine
  }

  /// What one side of a line row shows, or nil for filler and for rows that are not line rows.
  public func cell(on side: DiffSide) -> Cell? {
    guard let number = line(on: side) else { return nil }
    switch kind {
    case .context: return Cell(line: number, role: .context)
    case .change: return Cell(line: number, role: side == .old ? .removed : .added)
    case .fileHeader, .notice, .collapsed: return nil
    }
  }

  public struct Cell: Hashable, Sendable {
    public var line: Int
    public var role: Role
  }

  public enum Role: UInt8, Hashable, Sendable {
    case context
    case removed
    case added
  }
}

/// One file in a document.
public struct DiffFile: Hashable, Sendable, Identifiable {
  public var status: ChangedFile.Status
  /// Nil for added and untracked files.
  public var old: FileSide?
  /// Nil for deleted files.
  public var new: FileSide?
  public var content: Content
  /// This file's rows in ``DiffDocument/rows``, starting with its header.
  public var rows: Range<Int>
  /// The hunks as git printed them, kept so the Git module can rebuild the new side lazily.
  public var patch: PatchText?

  public init(
    status: ChangedFile.Status,
    old: FileSide?,
    new: FileSide?,
    content: Content,
    rows: Range<Int>,
    patch: PatchText? = nil
  ) {
    self.status = status
    self.old = old
    self.new = new
    self.content = content
    self.rows = rows
    self.patch = patch
  }

  /// The path to show: the new path, or the old one for deletions. Unique within a document.
  public var path: String { new?.path ?? old?.path ?? "" }
  public var id: String { path }

  /// The path the file was renamed or copied from.
  public var sourcePath: String? {
    switch status {
    case let .renamed(from, _), let .copied(from, _): from
    default: nil
    }
  }

  public var isUntracked: Bool { status == .untracked }
  public var modeChanged: Bool { old != nil && new != nil && old?.mode != new?.mode }

  /// The hunks of a text file, in order. Empty for every other kind of content.
  public var hunks: [Hunk] {
    if case let .text(hunks) = content { hunks } else { [] }
  }

  public func side(_ side: DiffSide) -> FileSide? {
    side == .old ? old : new
  }

  public enum Content: Hashable, Sendable {
    /// Text with these hunks. A pure rename or mode change has none, and shows one collapsed row.
    case text(hunks: [Hunk])
    /// Binary content that is not shown as text. An image, by its extension, opens in the image diff (see
    /// ``DiffFile/imageFormat``).
    case binary
    /// A file over the size limit, or an untracked file past one load's byte budget, shown with its size
    /// and without its content.
    case tooLarge(byteCount: Int)
    /// A wholly untracked directory over the file or size limit, collapsed into one entry. Counting stops
    /// at the limit, so the counts are lower bounds.
    case untrackedDirectory(fileCount: Int, byteCount: Int)
    /// A path with unresolved merge conflicts in the index, in the staged comparison. The working-tree
    /// comparison shows the file with its conflict markers instead.
    case unmerged
    /// A submodule. The sides' ``FileSide/blob`` ids are its commits.
    case submodule
    /// Content missing from a partial clone, which is never fetched, or an LFS file that cannot be read
    /// without writing into `.git/lfs`.
    case unavailable
    /// A generated file or a lockfile, such as `package-lock.json` or a file marked `linguist-generated`,
    /// collapsed to its counts until the reader asks to see its diff (see ``GeneratedFiles``).
    case generated(added: Int, removed: Int)
    /// A file stored in Git LFS, whose blobs are pointers to its content (issue #71). A side is nil where the
    /// file has none. An image opens in the image diff with its real content; another file can show its
    /// pointers' text diff, as a generated file shows its diff.
    case lfs(old: LFSPointer?, new: LFSPointer?)
  }
}

/// A file's hunk text as git printed it. Only the Git module reads it.
///
/// Hashing uses a digest computed once, so hashing a ``DiffFile`` or a ``ContentRequest`` does not walk
/// the hunk bytes.
public struct PatchText: Hashable, Sendable {
  /// From the first `@@` to the end of the file's section of the patch.
  let hunks: [UInt8]
  /// Whether the new side is rebuilt from nothing, as for a type change, rather than from the old side.
  let fromEmptyBase: Bool
  private let digest: Int

  init(hunks: [UInt8], fromEmptyBase: Bool = false) {
    self.hunks = hunks
    self.fromEmptyBase = fromEmptyBase
    var hasher = Hasher()
    hasher.combine(hunks.count)
    hunks.withUnsafeBytes { hasher.combine(bytes: $0) }
    self.digest = hasher.finalize()
  }

  public static func == (lhs: PatchText, rhs: PatchText) -> Bool {
    lhs.digest == rhs.digest && lhs.fromEmptyBase == rhs.fromEmptyBase && lhs.hunks == rhs.hunks
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(digest)
  }

  /// Bytes held, for memory accounting.
  public var byteCount: Int { hunks.count }
}

/// One side of one file: where it lives and what it holds.
public struct FileSide: Hashable, Sendable {
  public var path: String
  public var mode: FileMode
  /// The full blob id. Nil only when the content was not read, such as a file over the size limit.
  public var blob: ObjectID?
  /// The number of lines, for text content. Known when the document is built, so collapsed rows are final.
  public var lineCount: Int

  public init(path: String, mode: FileMode, blob: ObjectID?, lineCount: Int = 0) {
    self.path = path
    self.mode = mode
    self.blob = blob
    self.lineCount = lineCount
  }
}

/// One hunk of a text file.
public struct Hunk: Hashable, Sendable {
  /// The header's numbers. As git writes them, a start is one less than the first line when the count is 0.
  public var oldStart: Int
  public var oldCount: Int
  public var newStart: Int
  public var newCount: Int
  /// The text after the second `@@`, such as the enclosing function. Often empty.
  public var heading: String
  /// The hunk's line rows in ``DiffDocument/rows``.
  public var rows: Range<Int>

  public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, heading: String = "", rows: Range<Int>) {
    self.oldStart = oldStart
    self.oldCount = oldCount
    self.newStart = newStart
    self.newCount = newCount
    self.heading = heading
    self.rows = rows
  }

  /// The old lines the hunk covers, possibly empty.
  public var oldLines: Range<Int> { Hunk.lines(start: oldStart, count: oldCount) }
  /// The new lines the hunk covers, possibly empty.
  public var newLines: Range<Int> { Hunk.lines(start: newStart, count: newCount) }

  static func lines(start: Int, count: Int) -> Range<Int> {
    let first = count == 0 ? start + 1 : start
    return first..<(first + count)
  }
}

/// Lines a file adds and removes, counted from its change rows, so they follow what the diff shows, such as
/// whitespace changes left out. Files without text rows count none.
public struct LineCounts: Hashable, Sendable {
  public var added = 0
  public var removed = 0

  public init(added: Int = 0, removed: Int = 0) {
    self.added = added
    self.removed = removed
  }
}

extension DiffDocument {
  /// Each file's line counts, in file order. One pass over the rows.
  public func lineCounts() -> [LineCounts] {
    var counts = Array(repeating: LineCounts(), count: files.count)
    for (index, file) in files.enumerated() {
      if case let .generated(added, removed) = file.content { counts[index] = LineCounts(added: added, removed: removed) }
    }
    for row in rows where row.kind == .change {
      if row.oldLine != nil { counts[row.fileIndex].removed += 1 }
      if row.newLine != nil { counts[row.fileIndex].added += 1 }
    }
    return counts
  }
}

extension DiffDocument {
  /// The file a comment on `path` and `side` refers to now: the file at that path, or else the file git paired
  /// with it as a rename. On the new side, a file renamed from `path`; on the old side, the file whose base
  /// path is `path`. A comment follows its file through a rename (see docs/agentic-features.md, "Re-anchoring").
  public func fileIndex(following path: String, side: DiffSide) -> Int? {
    if let index = files.firstIndex(where: { $0.path == path }) { return index }
    switch side {
    case .new:
      return files.firstIndex { file in
        if case .renamed = file.status { return file.sourcePath == path }
        return false
      }
    case .old:
      return files.firstIndex { $0.old?.path == path }
    }
  }
}

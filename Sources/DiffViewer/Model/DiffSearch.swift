import Foundation
import Git

/// One place a search found its text: a side of a row, and a UTF-16 range of that side's line.
nonisolated public struct SearchMatch: Hashable, Sendable {
  public var row: Int
  public var side: DiffSide
  public var range: Range<Int>
}

/// Searches every line the diff shows, ignoring case (see docs/ux.md, "Search").
///
/// A change row's removed and added lines are searched separately. A context row shows the same line on
/// both sides, so it is searched once, on its new side, and its match is drawn on both. Lines hidden in
/// collapsed rows are not searched, since they are not on screen; showing them makes them searchable.
nonisolated enum DiffSearch {
  /// A search stops after this many matches, so a one-letter query on a large diff stays cheap. The count
  /// then says "or more".
  static let maximumMatches = 50_000
  /// At most this many sides load at once for a search.
  static let concurrentLoads = 4

  struct Result: Sendable {
    var matches: [SearchMatch]
    var isTruncated: Bool
  }

  /// Every match of `query` in `document`, in row order, old side before new.
  ///
  /// `loaded` holds the sides already loaded; `load` reads any other side, off the main actor. A side that
  /// cannot be loaded is skipped. Cancelling stops the search and returns what it found so far.
  static func search(
    _ query: String, in document: DiffDocument, loaded: [ObjectID: FileContent],
    limit: Int = maximumMatches, load: @escaping @Sendable (DiffFile, DiffSide) async -> FileContent?
  ) async -> Result {
    guard !query.isEmpty else { return Result(matches: [], isTruncated: false) }
    // The sides the search needs: every text side a line row shows.
    var needed: [(file: Int, side: DiffSide)] = []
    for (index, file) in document.files.enumerated() {
      guard case .text = file.content,
        file.rows.contains(where: { document.rows[$0].kind == .context || document.rows[$0].kind == .change })
      else { continue }
      for side in DiffSide.allCases where file.side(side)?.blob != nil && (file.side(side)?.lineCount ?? 0) > 0 {
        needed.append((index, side))
      }
    }
    var texts: [Int: FileContent] = [:]
    var missing: [(file: Int, side: DiffSide)] = []
    for (file, side) in needed {
      if let blob = document.files[file].side(side)?.blob, let content = loaded[blob] {
        texts[file * 2 + slot(side)] = content
      } else {
        missing.append((file, side))
      }
    }
    await withTaskGroup(of: (Int, FileContent?).self) { group in
      var next = 0
      func addNext() {
        guard next < missing.count else { return }
        let (file, side) = missing[next]
        next += 1
        let entry = document.files[file]
        group.addTask { (file * 2 + slot(side), Task.isCancelled ? nil : await load(entry, side)) }
      }
      for _ in 0..<concurrentLoads { addNext() }
      for await (key, content) in group {
        if let content { texts[key] = content }
        addNext()
      }
    }

    var matches: [SearchMatch] = []
    let pattern = query as NSString
    for (index, row) in document.rows.enumerated() {
      if index % 1_024 == 0, Task.isCancelled { break }
      let sides: [DiffSide]
      switch row.kind {
      case .context: sides = [.new]
      case .change: sides = DiffSide.allCases.filter { row.line(on: $0) != nil }
      case .fileHeader, .collapsed, .notice: continue
      }
      for side in sides {
        guard let line = row.line(on: side), let content = texts[row.fileIndex * 2 + slot(side)], line <= content.lineCount
        else { continue }
        let text = content.line(line) as NSString
        var start = 0
        while start < text.length {
          let found = text.range(of: pattern as String, options: [.caseInsensitive], range: NSRange(location: start, length: text.length - start))
          guard found.location != NSNotFound, found.length > 0 else { break }
          matches.append(SearchMatch(row: index, side: side, range: found.location..<NSMaxRange(found)))
          if matches.count >= limit { return Result(matches: matches, isTruncated: true) }
          start = NSMaxRange(found)
        }
      }
    }
    return Result(matches: matches, isTruncated: false)
  }

  private static func slot(_ side: DiffSide) -> Int { side == .old ? 0 : 1 }

  /// The index of the first match at or after a row, or nil when there is none.
  static func firstMatch(atOrAfter row: Int, in matches: [SearchMatch]) -> Int? {
    var low = 0
    var high = matches.count
    while low < high {
      let middle = (low + high) / 2
      if matches[middle].row < row { low = middle + 1 } else { high = middle }
    }
    return low < matches.count ? low : nil
  }
}

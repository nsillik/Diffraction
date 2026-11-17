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
/// collapsed rows are not matches, since they are not on screen, but each collapsed row counts the matches
/// it hides, so a search never claims "No matches" for text that is only hidden.
///
/// Files are searched in order, a few loading ahead, and each file's text is dropped once its rows are
/// searched, so a search holds a handful of files at a time however large the changeset.
nonisolated enum DiffSearch {
  /// A search stops after this many matches, so a one-letter query on a large diff stays cheap. The count
  /// then says "or more".
  static let maximumMatches = 50_000
  /// At most this many files load ahead of the one being searched.
  static let concurrentLoads = 4

  struct Result: Sendable {
    var matches: [SearchMatch]
    var isTruncated: Bool
    /// Matches hidden in each collapsed row, by row.
    var hiddenMatches: [Int: Int] = [:]
  }

  /// What a pass searches: the lines on screen, or the lines collapsed rows hide.
  enum Pass: Sendable {
    case shown
    case hidden
  }

  /// Every match of `query` in `document`, in row order, old side before new, or with `.hidden`, how many
  /// matches each collapsed row hides. The model runs the shown pass first, so results appear before the
  /// slower count of hidden lines, which are most of a typical file.
  ///
  /// `loaded` holds the sides already loaded; `load` reads any other side, off the main actor. A side that
  /// cannot be loaded is skipped. With `only`, just those files are searched, as after a refresh that left
  /// the others as they were. Cancelling stops the search and returns what it found so far.
  static func search(
    _ query: String, in document: DiffDocument, loaded: [ObjectID: FileContent], pass: Pass = .shown,
    only: Set<Int>? = nil, limit: Int = maximumMatches,
    load: @escaping @Sendable (DiffFile, DiffSide) async -> FileContent?
  ) async -> Result {
    guard !query.isEmpty else { return Result(matches: [], isTruncated: false) }
    // The files with lines to search, in order.
    let files = document.files.indices.filter { index in
      if let only, !only.contains(index) { return false }
      guard case .text = document.files[index].content else { return false }
      return document.files[index].rows.contains { row in
        switch document.rows[row].kind {
        case .context, .change: pass == .shown
        case .collapsed: pass == .hidden
        case .fileHeader, .notice: false
        }
      }
    }
    var result = Result(matches: [], isTruncated: false)
    await withTaskGroup(of: (Int, [FileContent?]).self) { group in
      var started = 0
      var searched = 0
      var ready: [Int: [FileContent?]] = [:]
      func startLoads() {
        while started < files.count, started - searched < concurrentLoads {
          let file = files[started]
          started += 1
          let entry = document.files[file]
          let preloaded = DiffSide.allCases.map { entry.side($0)?.blob.flatMap { loaded[$0] } }
          group.addTask {
            var texts: [FileContent?] = []
            for (offset, side) in DiffSide.allCases.enumerated() {
              // Hidden lines are counted on the new side only, so the old side is not read for them.
              if pass == .hidden, side == .old {
                texts.append(nil)
              } else if let content = preloaded[offset] {
                texts.append(content)
              } else if entry.side(side)?.blob != nil, (entry.side(side)?.lineCount ?? 0) > 0, !Task.isCancelled {
                texts.append(await load(entry, side))
              } else {
                texts.append(nil)
              }
            }
            return (file, texts)
          }
        }
      }
      startLoads()
      while searched < files.count {
        if let texts = ready.removeValue(forKey: files[searched]) {
          let complete = autoreleasepool {
            scan(file: files[searched], texts: texts, query: query, in: document, pass: pass, limit: limit, into: &result)
          }
          searched += 1
          if !complete || Task.isCancelled {
            group.cancelAll()
            return
          }
          startLoads()
          continue
        }
        guard let (file, texts) = await group.next() else { break }
        ready[file] = texts
      }
    }
    return result
  }

  /// Searches one file's rows. False when the limit was reached.
  private static func scan(
    file: Int, texts: [FileContent?], query: String, in document: DiffDocument, pass: Pass, limit: Int,
    into result: inout Result
  ) -> Bool {
    func ranges(of side: DiffSide, line: Int) -> [Range<Int>] {
      guard let content = texts[side == .old ? 0 : 1], line >= 1, line <= content.lineCount else { return [] }
      // A native string straight from the line's bytes, so nothing is bridged or kept.
      let text: NSString =
        content.encoding == .utf8
        ? content.lineBytes(line).withUnsafeBufferPointer { buffer in
          buffer.baseAddress.flatMap { NSString(bytes: $0, length: buffer.count, encoding: NSUTF8StringEncoding) }
        } ?? "" : content.line(line) as NSString
      var found: [Range<Int>] = []
      var start = 0
      while start < text.length {
        let range = text.range(
          of: query, options: [.caseInsensitive], range: NSRange(location: start, length: text.length - start))
        guard range.location != NSNotFound, range.length > 0 else { break }
        found.append(range.location..<NSMaxRange(range))
        start = NSMaxRange(range)
      }
      return found
    }
    for index in document.files[file].rows {
      let row = document.rows[index]
      switch row.kind {
      case .context, .change:
        guard pass == .shown else { continue }
        let sides: [DiffSide] = row.kind == .context ? [.new] : DiffSide.allCases.filter { row.line(on: $0) != nil }
        for side in sides {
          guard let line = row.line(on: side) else { continue }
          for range in ranges(of: side, line: line) {
            result.matches.append(SearchMatch(row: index, side: side, range: range))
            if result.matches.count >= limit {
              result.isTruncated = true
              return false
            }
          }
        }
      case .collapsed:
        guard pass == .hidden else { continue }
        // Hidden lines read the same on both sides; they are counted on the new side.
        guard let lines = document.hiddenLines(collapsedRow: index).new else { continue }
        let count = lines.reduce(0) { $0 + ranges(of: .new, line: $1).count }
        if count > 0 { result.hiddenMatches[index] = count }
      case .fileHeader, .notice:
        continue
      }
    }
    return true
  }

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

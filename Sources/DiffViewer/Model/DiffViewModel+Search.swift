import Foundation
import Git

/// The current match by where it is, rather than its index, which a refresh changes.
struct SearchMatchKey: Hashable {
  var path: String
  var side: DiffSide
  var line: Int
  var start: Int
}

/// One search across every file of the diff (see docs/ux.md, "Search").
extension DiffViewModel {
  /// How long typing pauses before the search runs.
  public static let searchDelay: Duration = .milliseconds(120)

  /// Searches for `query`, after a short pause so typing does not search for every letter. An empty query
  /// ends the search. When the results arrive, the first match at or after the cursor, or the top of the
  /// screen, becomes current, and the view goes to it.
  public func search(_ query: String) {
    guard query != searchQuery else { return }
    searchQuery = query
    currentMatchKey = nil
    runSearch(delay: Self.searchDelay, selectFirst: true)
  }

  /// Ends the search and its highlights.
  public func endSearch() {
    search("")
  }

  /// The document changed: the matches move to the rows that now show their lines, then the document is
  /// searched again at once, keeping the current match where it can.
  ///
  /// The matches move before the view draws the new document, so none is drawn on a row that now shows
  /// something else. A match whose side's text changed is dropped until the new search finds it again, and
  /// the counts of hidden matches wait for it too.
  func searchDocumentChanged(from previous: DiffDocument) {
    guard !searchQuery.isEmpty else { return }
    carryMatches(from: previous)
    runSearch(delay: nil, selectFirst: false)
  }

  private func carryMatches(from previous: DiffDocument) {
    let filesByPath = Dictionary(
      document.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
    // Each file side's rows by line, built only for sides with matches.
    var rowsByLine: [Int: [Int: Int]] = [:]
    func row(file: Int, side: DiffSide, line: Int) -> Int? {
      let key = file * 2 + (side == .old ? 0 : 1)
      if rowsByLine[key] == nil {
        var map: [Int: Int] = [:]
        for index in document.files[file].rows {
          let row = document.rows[index]
          if row.kind == .context || row.kind == .change, let shown = row.line(on: side) { map[shown] = index }
        }
        rowsByLine[key] = map
      }
      return rowsByLine[key]?[line]
    }
    var carried: [SearchMatch] = []
    carried.reserveCapacity(searchMatches.count)
    for match in searchMatches where previous.rows.indices.contains(match.row) {
      let before = previous.rows[match.row]
      let file = previous.files[before.fileIndex]
      guard let target = filesByPath[file.path], let line = before.line(on: match.side),
        document.files[target].side(match.side)?.blob == file.side(match.side)?.blob,
        let now = row(file: target, side: match.side, line: line)
      else { continue }
      carried.append(SearchMatch(row: now, side: match.side, range: match.range))
    }
    carried.sort { ($0.row, $0.side.rawValue, $0.range.lowerBound) < ($1.row, $1.side.rawValue, $1.range.lowerBound) }
    searchMatches = carried
    hiddenMatches = [:]
    var counts: [Int: Int] = [:]
    for match in carried { counts[document.rows[match.row].fileIndex, default: 0] += 1 }
    matchCountsByFile = counts
    currentMatch = currentMatchKey.flatMap { key in carried.firstIndex { self.key(of: $0) == key } }
  }

  private func runSearch(delay: Duration?, selectFirst: Bool) {
    searchTask?.cancel()
    guard !searchQuery.isEmpty else {
      searchTask = nil
      isSearching = false
      setSearchResult(DiffSearch.Result(matches: [], isTruncated: false), selectFirst: false)
      return
    }
    isSearching = true
    let query = searchQuery
    let document = document
    let loaded = loadedContents
    let load = searchLoader()
    let clock = searchClock
    searchTask = Task { [weak self] in
      if let delay {
        do { try await clock.sleep(for: delay) } catch { return }
      }
      let result = await Self.searchOffMainActor(query, document, loaded, .shown, load)
      guard !Task.isCancelled, let self, self.isCurrent(query, document) else { return }
      self.isSearching = false
      self.setSearchResult(result, selectFirst: selectFirst)
      // Then the lines collapsed rows hide, which can take several times as long.
      let hidden = await Self.searchOffMainActor(query, document, self.loadedContents, .hidden, load)
      guard !Task.isCancelled, self.isCurrent(query, document) else { return }
      self.searchTask = nil
      self.hiddenMatches = hidden.hiddenMatches
      self.view?.modelDidChangeSearch()
    }
  }

  /// Whether a search's results still describe the search and the document on screen.
  private func isCurrent(_ query: String, _ document: DiffDocument) -> Bool {
    searchQuery == query && self.document.generation == document.generation
      && self.document.rows.count == document.rows.count
  }

  @concurrent
  nonisolated private static func searchOffMainActor(
    _ query: String, _ document: DiffDocument, _ loaded: [ObjectID: FileContent], _ pass: DiffSearch.Pass,
    _ load: @escaping @Sendable (DiffFile, DiffSide) async -> FileContent?
  ) async -> DiffSearch.Result {
    await DiffSearch.search(query, in: document, loaded: loaded, pass: pass, load: load)
  }

  private func setSearchResult(_ result: DiffSearch.Result, selectFirst: Bool) {
    searchMatches = result.matches
    searchIsTruncated = result.isTruncated
    hiddenMatches = [:]
    var counts: [Int: Int] = [:]
    for match in result.matches { counts[document.rows[match.row].fileIndex, default: 0] += 1 }
    matchCountsByFile = counts
    if let key = currentMatchKey, let index = result.matches.firstIndex(where: { self.key(of: $0) == key }) {
      currentMatch = index
    } else if selectFirst, !result.matches.isEmpty {
      let origin = cursor.map(\.row) ?? (visibleRows.isEmpty ? 0 : visibleRows.lowerBound)
      go(toMatch: DiffSearch.firstMatch(atOrAfter: origin, in: result.matches) ?? 0)
    } else {
      // The current match left, or there is none: the next step starts from the cursor.
      currentMatch = nil
      currentMatchKey = nil
    }
    view?.modelDidChangeSearch()
  }

  private func key(of match: SearchMatch) -> SearchMatchKey {
    let row = document.rows[match.row]
    return SearchMatchKey(
      path: document.files[row.fileIndex].path, side: match.side, line: row.line(on: match.side) ?? 0,
      start: match.range.lowerBound)
  }

  public var canStepThroughMatches: Bool { !searchMatches.isEmpty }

  /// Goes to the next match, from the current one or the cursor, and wraps from the last to the first.
  public func nextMatch() {
    guard !searchMatches.isEmpty else { return }
    if let currentMatch {
      go(toMatch: (currentMatch + 1) % searchMatches.count)
    } else {
      let origin = (cursor?.row ?? (visibleRows.isEmpty ? -1 : visibleRows.lowerBound - 1)) + 1
      go(toMatch: DiffSearch.firstMatch(atOrAfter: origin, in: searchMatches) ?? 0)
    }
  }

  /// Goes to the previous match, and wraps from the first to the last.
  public func previousMatch() {
    guard !searchMatches.isEmpty else { return }
    if let currentMatch {
      go(toMatch: (currentMatch - 1 + searchMatches.count) % searchMatches.count)
    } else {
      let origin = cursor?.row ?? visibleRows.lowerBound
      let next = DiffSearch.firstMatch(atOrAfter: origin, in: searchMatches) ?? searchMatches.count
      go(toMatch: (next - 1 + searchMatches.count) % searchMatches.count)
    }
  }

  /// Makes a match current and puts the cursor on its line, so `c` comments on it.
  private func go(toMatch index: Int) {
    let previous = currentMatch
    currentMatch = index
    let match = searchMatches[index]
    currentMatchKey = key(of: match)
    isExtendingLines = false
    let target = DiffNavigation.normalized(DiffCursor(row: match.row, side: match.side), in: document.rows, unified: isUnified)
    setCursor(target, selection: nil, reveal: true)
    if previous != index { view?.modelDidChangeSearch() }
  }

  /// "3 of 120", "120 matches", "No matches", or "Searching…", for the search field.
  public var searchStatus: String {
    if searchQuery.isEmpty { return "" }
    if isSearching && searchMatches.isEmpty { return "Searching\u{2026}" }
    let hidden = hiddenMatches.values.reduce(0, +)
    if searchMatches.isEmpty {
      return hidden == 0 ? "No matches" : "No matches in shown lines, \(hidden.formatted()) hidden"
    }
    let total = searchMatches.count.formatted() + (searchIsTruncated ? "+" : "")
    let place =
      currentMatch.map { "\(($0 + 1).formatted()) of \(total)" }
      ?? "\(total) \(searchMatches.count == 1 ? "match" : "matches")"
    return hidden == 0 ? place : "\(place), \(hidden.formatted()) hidden"
  }

  /// The search marks on one side of a row. A context row shows its line on both sides, so its matches
  /// are drawn on both.
  func searchMarks(row index: Int, side: DiffSide) -> [DiffRenderer.TextMark] {
    guard !searchMatches.isEmpty, var match = DiffSearch.firstMatch(atOrAfter: index, in: searchMatches) else {
      return []
    }
    let isContext = document.rows.indices.contains(index) && document.rows[index].kind == .context
    var marks: [DiffRenderer.TextMark] = []
    while match < searchMatches.count, searchMatches[match].row == index {
      if searchMatches[match].side == side || isContext {
        marks.append(
          DiffRenderer.TextMark(range: searchMatches[match].range, style: match == currentMatch ? .currentMatch : .match))
      }
      match += 1
    }
    return marks
  }
}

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

  /// The document changed: search it again at once, keeping the current match where it can.
  func searchDocumentChanged() {
    guard !searchQuery.isEmpty else { return }
    runSearch(delay: nil, selectFirst: false)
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
      let result = await Self.searchOffMainActor(query, document, loaded, load)
      guard !Task.isCancelled, let self, self.searchQuery == query, self.document.generation == document.generation,
        self.document.rows.count == document.rows.count
      else { return }
      self.isSearching = false
      self.searchTask = nil
      self.setSearchResult(result, selectFirst: selectFirst)
    }
  }

  @concurrent
  nonisolated private static func searchOffMainActor(
    _ query: String, _ document: DiffDocument, _ loaded: [ObjectID: FileContent],
    _ load: @escaping @Sendable (DiffFile, DiffSide) async -> FileContent?
  ) async -> DiffSearch.Result {
    await DiffSearch.search(query, in: document, loaded: loaded, load: load)
  }

  private func setSearchResult(_ result: DiffSearch.Result, selectFirst: Bool) {
    searchMatches = result.matches
    searchIsTruncated = result.isTruncated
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
    if searchMatches.isEmpty { return "No matches" }
    let total = searchMatches.count.formatted() + (searchIsTruncated ? "+" : "")
    guard let currentMatch else { return "\(total) \(searchMatches.count == 1 ? "match" : "matches")" }
    return "\((currentMatch + 1).formatted()) of \(total)"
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

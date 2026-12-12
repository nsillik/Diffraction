import Foundation
import Git

/// The current match by where it is, rather than its index, which a refresh changes.
struct SearchMatchKey: Hashable {
  var path: String
  var side: DiffSide
  var line: Int
  var start: Int
}

/// The files a search covers: all of them, or those at some paths.
enum SearchScope {
  case all
  case paths(Set<String>)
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
    currentHiddenRow = nil
    runSearch(delay: Self.searchDelay, selectFirst: true)
  }

  /// Ends the search and its highlights.
  public func endSearch() {
    search("")
  }

  /// The document changed: the matches move to the rows that now show their lines, then the files that
  /// changed are searched again at once, keeping the current match where it can.
  ///
  /// The matches move before the view draws the new document, so none is drawn on a row that now shows
  /// something else. A match whose side's text changed is dropped until the new search finds it again. A
  /// file whose text and rows are as they were keeps its matches and hidden counts and is not searched
  /// again, so a refresh costs what it changed, not the whole changeset.
  func searchDocumentChanged(from previous: DiffDocument) {
    currentHiddenRow = nil
    guard !searchQuery.isEmpty else { return }
    var changed = carryMatches(from: previous)
    let selectFirst = selectsMatchAfterReveal
    selectsMatchAfterReveal = false
    // Files a search still in flight had yet to finish are searched again too. A truncated search found
    // only part of the matches, so it starts over.
    var everything = searchIsTruncated
    switch pendingSearch {
    case .all?: everything = true
    case let .paths(paths)?:
      changed.formUnion(document.files.indices.filter { paths.contains(document.files[$0].path) })
    case nil: break
    }
    guard everything || !changed.isEmpty else {
      view?.modelDidChangeSearch()
      return
    }
    runSearch(delay: nil, selectFirst: selectFirst, only: everything ? nil : changed)
  }

  /// Moves the matches to the new document, and returns the files to search again: those that are new, or
  /// whose text or rows changed. The others keep their hidden counts too.
  private func carryMatches(from previous: DiffDocument) -> Set<Int> {
    let previousByPath = Dictionary(
      previous.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
    let filesByPath = Dictionary(
      document.files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { first, _ in first })
    // Carry matches only between the first occurrences of a path. Search later copies independently.
    var unchanged: [Int: Int] = [:]
    var changed = Set<Int>()
    for (index, file) in document.files.enumerated() {
      // Only text is searched, so a binary or other notice never needs it.
      guard case .text = file.content else { continue }
      if filesByPath[file.path] == index, let before = previousByPath[file.path],
        Self.searchesAlike(previous, before, document, index)
      {
        unchanged[before] = index
      } else {
        changed.insert(index)
      }
    }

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
      guard previousByPath[file.path] == before.fileIndex, let target = filesByPath[file.path],
        let line = before.line(on: match.side),
        document.files[target].side(match.side)?.blob == file.side(match.side)?.blob,
        let now = row(file: target, side: match.side, line: line)
      else { continue }
      carried.append(SearchMatch(row: now, side: match.side, range: match.range))
    }
    carried.sort { ($0.row, $0.side.rawValue, $0.range.lowerBound) < ($1.row, $1.side.rawValue, $1.range.lowerBound) }
    searchMatches = carried

    // A collapsed row of an unchanged file is at the same offset in its file.
    var hidden: [Int: Int] = [:]
    for (row, count) in hiddenMatches where previous.rows.indices.contains(row) {
      let before = previous.rows[row].fileIndex
      guard let now = unchanged[before] else { continue }
      hidden[document.files[now].rows.lowerBound + row - previous.files[before].rows.lowerBound] = count
    }
    hiddenMatches = hidden

    var counts: [Int: Int] = [:]
    for match in carried { counts[document.rows[match.row].fileIndex, default: 0] += 1 }
    matchCountsByFile = counts
    currentMatch = currentMatchKey.flatMap { key in carried.firstIndex { self.key(of: $0) == key } }
    return changed
  }

  /// Whether a search finds the same in a file of two documents: the same text on each side, and the same
  /// rows, so matches and hidden counts carry over by offset.
  private static func searchesAlike(_ previous: DiffDocument, _ old: Int, _ document: DiffDocument, _ new: Int) -> Bool {
    let before = previous.files[old]
    let after = document.files[new]
    // Both are text (only text files are compared); their hunks name rows, which move, so the rows
    // themselves are compared below.
    guard case .text = before.content, before.old?.blob == after.old?.blob, before.new?.blob == after.new?.blob,
      before.rows.count == after.rows.count
    else { return false }
    // Blobs are nil for working-tree sides, whose text can change without a new id.
    guard before.old.map({ $0.blob != nil }) ?? true, before.new.map({ $0.blob != nil }) ?? true else { return false }
    for offset in 0..<before.rows.count {
      let a = previous.rows[before.rows.lowerBound + offset]
      let b = document.rows[after.rows.lowerBound + offset]
      if a.kind != b.kind || a.oldLine != b.oldLine || a.newLine != b.newLine { return false }
    }
    return true
  }

  private func runSearch(delay: Duration?, selectFirst: Bool, only: Set<Int>? = nil) {
    searchTask?.cancel()
    guard !searchQuery.isEmpty else {
      searchTask = nil
      isSearching = false
      isCountingHidden = false
      pendingSearch = nil
      setSearchResult(DiffSearch.Result(matches: [], isTruncated: false), selectFirst: false)
      return
    }
    isSearching = true
    isCountingHidden = true
    let query = searchQuery
    let document = document
    pendingSearch = only.map { only in .paths(Set(only.map { document.files[$0].path })) } ?? .all
    let kept = Self.matchCount(of: searchMatches, outside: only, in: document)
    let loaded = loadedContents
    let load = searchLoader()
    let clock = searchClock
    searchTask = Task { [weak self] in
      if let delay {
        do { try await clock.sleep(for: delay) } catch { return }
      }
      var result = await Self.searchOffMainActor(
        query, document, loaded, .shown, only, DiffSearch.maximumMatches - kept, load)
      guard !Task.isCancelled, let self, self.isCurrent(query, document) else { return }
      if let only {
        // The files that did not change keep the matches carried over.
        result.matches = (self.searchMatches.filter { !only.contains(document.rows[$0.row].fileIndex) } + result.matches)
          .sorted { ($0.row, $0.side.rawValue, $0.range.lowerBound) < ($1.row, $1.side.rawValue, $1.range.lowerBound) }
      }
      let keptHidden = only.map { only in self.hiddenMatches.filter { !only.contains(document.rows[$0.key].fileIndex) } }
      self.isSearching = false
      self.setSearchResult(result, selectFirst: selectFirst, hidden: keptHidden ?? [:])
      // Then the lines collapsed rows hide, which can take several times as long.
      let hidden = await Self.searchOffMainActor(
        query, document, self.loadedContents, .hidden, only, DiffSearch.maximumMatches, load)
      guard !Task.isCancelled, self.isCurrent(query, document) else { return }
      self.searchTask = nil
      self.pendingSearch = nil
      self.isCountingHidden = false
      self.hiddenMatches.merge(hidden.hiddenMatches) { _, new in new }
      self.view?.modelDidChangeSearch()
    }
  }

  /// How many matches lie in files outside `only`, which a partial search keeps.
  nonisolated private static func matchCount(of matches: [SearchMatch], outside only: Set<Int>?, in document: DiffDocument)
    -> Int
  {
    guard let only else { return 0 }
    return matches.count { document.rows.indices.contains($0.row) && !only.contains(document.rows[$0.row].fileIndex) }
  }

  /// Whether a search's results still describe the search and the document on screen.
  private func isCurrent(_ query: String, _ document: DiffDocument) -> Bool {
    searchQuery == query && self.document.generation == document.generation
      && self.document.rows.count == document.rows.count
  }

  @concurrent
  nonisolated private static func searchOffMainActor(
    _ query: String, _ document: DiffDocument, _ loaded: [ObjectID: FileContent], _ pass: DiffSearch.Pass,
    _ only: Set<Int>?, _ limit: Int, _ load: @escaping @Sendable (DiffFile, DiffSide) async -> FileContent?
  ) async -> DiffSearch.Result {
    await DiffSearch.search(query, in: document, loaded: loaded, pass: pass, only: only, limit: max(1, limit), load: load)
  }

  private func setSearchResult(_ result: DiffSearch.Result, selectFirst: Bool, hidden: [Int: Int] = [:]) {
    searchMatches = result.matches
    searchIsTruncated = result.isTruncated
    hiddenMatches = hidden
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

  /// Whether `n` and `N` have somewhere to go: a match, or a collapsed row that hides some.
  public var canStepThroughMatches: Bool { !searchMatches.isEmpty || !hiddenMatches.isEmpty }

  /// How many matches each file's collapsed rows hide, by file index.
  public var hiddenMatchCountsByFile: [Int: Int] {
    var counts: [Int: Int] = [:]
    for (row, count) in hiddenMatches where document.rows.indices.contains(row) {
      counts[document.rows[row].fileIndex, default: 0] += count
    }
    return counts
  }

  /// Goes to the next match, from the current one or the cursor, and wraps from the last to the first. A
  /// collapsed row that hides matches is a stop too, so hidden matches are never out of reach: Return there
  /// shows its lines.
  public func nextMatch() {
    let hidden = hiddenMatches.keys.sorted()
    guard !searchMatches.isEmpty || !hidden.isEmpty else { return }
    var shown: Int?
    var stop: Int?
    if let currentMatch {
      shown = currentMatch + 1 < searchMatches.count ? currentMatch + 1 : nil
      let row = searchMatches[currentMatch].row
      stop = hidden.first { $0 > row }
    } else {
      let origin =
        currentHiddenRow.map { $0 + 1 } ?? ((cursor?.row ?? (visibleRows.isEmpty ? -1 : visibleRows.lowerBound - 1)) + 1)
      shown = DiffSearch.firstMatch(atOrAfter: origin, in: searchMatches)
      stop = hidden.first { $0 >= origin }
    }
    if shown == nil, stop == nil {
      // Past the last: wrap to the first.
      shown = searchMatches.isEmpty ? nil : 0
      stop = hidden.first
    }
    step(shown: shown, stop: stop, forward: true)
  }

  /// Goes to the previous match, or collapsed row that hides some, and wraps from the first to the last.
  public func previousMatch() {
    let hidden = hiddenMatches.keys.sorted()
    guard !searchMatches.isEmpty || !hidden.isEmpty else { return }
    var shown: Int?
    var stop: Int?
    if let currentMatch {
      shown = currentMatch > 0 ? currentMatch - 1 : nil
      let row = searchMatches[currentMatch].row
      stop = hidden.last { $0 < row }
    } else {
      let origin = currentHiddenRow ?? cursor?.row ?? visibleRows.lowerBound
      let next = DiffSearch.firstMatch(atOrAfter: origin, in: searchMatches) ?? searchMatches.count
      shown = next > 0 ? next - 1 : nil
      stop = hidden.last { $0 < origin }
    }
    if shown == nil, stop == nil {
      shown = searchMatches.isEmpty ? nil : searchMatches.count - 1
      stop = hidden.last
    }
    step(shown: shown, stop: stop, forward: false)
  }

  /// Goes to whichever of a match and a collapsed row comes first in the direction of travel.
  private func step(shown: Int?, stop: Int?, forward: Bool) {
    switch (shown, stop) {
    case let (shown?, stop?):
      let row = searchMatches[shown].row
      if forward ? stop < row : stop > row { go(toHiddenRow: stop) } else { go(toMatch: shown) }
    case let (shown?, nil): go(toMatch: shown)
    case let (nil, stop?): go(toHiddenRow: stop)
    case (nil, nil): break
    }
  }

  /// Makes a match current and puts the cursor on its line, so `c` comments on it.
  private func go(toMatch index: Int) {
    let previous = currentMatch
    let wasOnStop = currentHiddenRow != nil
    currentMatch = index
    currentHiddenRow = nil
    let match = searchMatches[index]
    currentMatchKey = key(of: match)
    isExtendingLines = false
    let target = DiffNavigation.normalized(DiffCursor(row: match.row, side: match.side), in: document.rows, unified: isUnified)
    setCursor(target, selection: nil, reveal: false)
    // The match itself, which in a wrapped line can be far below the row's top.
    view?.modelRequestsReveal(.text(row: match.row, side: match.side, offset: match.range.lowerBound))
    if previous != index || wasOnStop { view?.modelDidChangeSearch() }
  }

  /// Puts the cursor on a collapsed row that hides matches, so Return shows them.
  private func go(toHiddenRow row: Int) {
    currentMatch = nil
    currentMatchKey = nil
    currentHiddenRow = row
    isExtendingLines = false
    setCursor(DiffCursor(row: row, side: cursor?.side ?? .new), selection: nil, reveal: true)
    view?.modelDidChangeSearch()
  }

  /// Where the search is, for the find bar and VoiceOver: "3 of 120 in 8 files", "120 matches in 8 files,
  /// 5 hidden", "No matches in shown lines, 3 hidden", "No matches", or "Searching…". On a collapsed row
  /// that hides matches: "2 hidden here, 120 matches in 8 files, 5 hidden in all", or "1 hidden here".
  public var searchStatus: String {
    if searchQuery.isEmpty { return "" }
    let hidden = hiddenMatches.values.reduce(0, +)
    // With nothing shown, "No matches" waits for the hidden lines, so it is never said too soon.
    if searchMatches.isEmpty && (isSearching || isCountingHidden) && hidden == 0 { return "Searching\u{2026}" }
    var text: String
    if searchMatches.isEmpty {
      text = hidden == 0 ? "No matches" : "No matches in shown lines"
    } else {
      let total = searchMatches.count.formatted() + (searchIsTruncated ? "+" : "")
      let place =
        currentMatch.map { "\(($0 + 1).formatted()) of \(total)" }
        ?? "\(total) \(searchMatches.count == 1 && !searchIsTruncated ? "match" : "matches")"
      let files = matchCountsByFile.count
      text = "\(place) in \(files == 1 ? "1 file" : "\(files.formatted()) files")"
    }
    if let currentHiddenRow, let here = hiddenMatches[currentHiddenRow] {
      // On a collapsed row: what it hides first, then the shown matches, then the hidden ones in all.
      let place = "\(here.formatted()) hidden here"
      let all = hidden > here ? "\(hidden.formatted()) hidden in all" : nil
      let shown = searchMatches.isEmpty ? nil : text
      return ([place] + [shown, all].compactMap { $0 }).joined(separator: ", ")
    }
    if hidden > 0 { text += ", \(hidden.formatted()) hidden" }
    return text
  }

  /// What VoiceOver says on reaching a collapsed row that hides matches.
  public var hiddenStopAnnouncement: String? {
    guard let currentHiddenRow, let here = hiddenMatches[currentHiddenRow] else { return nil }
    return "\(here == 1 ? "1 match" : "\(here.formatted()) matches") in collapsed lines. Press Return to show them."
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


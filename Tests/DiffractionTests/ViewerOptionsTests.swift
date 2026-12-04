import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import Testing

@testable import Diffraction

/// The window's whitespace toggle, and lines revealed while a refresh job runs.
extension LiveRefreshTests {
  @Test func hidingWhitespaceReloadsWithANewRefresher() async {
    let documents = LockIsolated<[Bool]>([])
    let refreshers = LockIsolated<[Bool]>([])
    let repository = repository
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { repository, _, following in
          documents.withValue { $0.append(repository.ignoresWhitespace) }
          var document = SampleDiff.document(following: following)
          document.ignoresWhitespace = repository.ignoresWhitespace
          return document
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { repository, _ in
        refreshers.withValue { $0.append(repository.ignoresWhitespace) }
        return ScriptedRefresher([])
      }
      $0.continuousClock = TestClock()
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      let task = Task { await model.task() }
      await eventually("the first document loads") { model.diff != nil }
      let diff = model.diff
      #expect(!model.ignoresWhitespace)

      await model.whitespaceToggled()
      #expect(model.ignoresWhitespace)
      #expect(model.repository?.ignoresWhitespace == true)
      // The same diff shows the new document, so the reader keeps their place.
      #expect(model.diff === diff)
      #expect(model.diff?.document.ignoresWhitespace == true)
      #expect(model.diff?.repository.ignoresWhitespace == true)

      await model.whitespaceToggled()
      #expect(model.diff?.document.ignoresWhitespace == false)
      task.cancel()
      await task.value
    }
    #expect(documents.value == [false, true, false])
    #expect(refreshers.value == [false, true, false])
  }

  /// The reader shows hidden lines while a refresh job runs: the job's update is built from the document
  /// before, so it is refused, and the reload that follows keeps the lines shown.
  @Test func linesRevealedDuringARefreshStayRevealed() async {
    let (opened, open) = AsyncStream.makeStream(of: Void.self)
    let refresher = ScriptedRefresher([
      { document in
        for await _ in opened { break }
        return Self.update(changing: 0, after: document)
      }
    ])
    let calls = LockIsolated<[String]>([])
    await run([refresher], calls: calls) { model in
      await eventually("the job has started") { await refresher.askedAfter == [0] }
      let diff = model.diff!
      let row = diff.document.rows.indices.first {
        diff.document.rows[$0].kind == .collapsed && diff.expansions(forCollapsedRow: $0).count == 3
      }!
      let path = diff.document.files[diff.document.rows[row].fileIndex].path
      diff.expand(collapsedRow: row, .first(20))
      #expect(diff.document.generation == 1)

      open.yield()
      await eventually("the window reloads") { await refresher.askedAfter == [0, 2] }
      #expect(diff.document.generation == 2)
      let file = diff.document.files.firstIndex { $0.path == path }!
      #expect(diff.document.revealedLines[file]?.isEmpty == false)
    }
    #expect(calls.value == ["refresher", "document", "document"])
  }

  /// Replacing the refresher ends the wait on the old one, so its next job is never run and refused.
  @Test func togglingWhitespaceEndsTheOldRefreshersWait() async {
    let (opened, open) = AsyncStream.makeStream(of: Void.self)
    let old = ScriptedRefresher([
      { document in
        for await _ in opened { break }
        try Task.checkCancellation()
        return Self.update(changing: 0, after: document)
      }
    ])
    let new = ScriptedRefresher([])
    let calls = LockIsolated<[String]>([])
    await run([old, new], calls: calls) { model in
      await eventually("the old refresher is waited on") { await old.askedAfter == [0] }
      await model.whitespaceToggled()
      await eventually("the new refresher is waited on") { await new.askedAfter == [1] }
      open.yield()
      #expect(model.diff?.document.generation == 1)
    }
    #expect(calls.value == ["refresher", "document", "refresher", "document"])
  }

  /// A reload that stands in for a refused refresh marks the files it changed, as the refresh would have.
  @Test func aReloadAfterARefusedRefreshMarksChangedFiles() async {
    let loads = LockIsolated(0)
    let repository = repository
    let refresher = ScriptedRefresher([{ Self.update(changing: 0, after: $0, fromGeneration: 9) }])
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in
          var document = SampleDiff.document(following: following)
          // The second load sees file 2 edited.
          if loads.withValue({ $0 += 1; return $0 }) > 1 {
            document.files[2].new?.blob = ObjectID(String(repeating: "e", count: 40))
          }
          return document
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in refresher }
      $0.continuousClock = TestClock()
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      let task = Task { await model.task() }
      await eventually("the window reloads") { await refresher.askedAfter == [0, 1] }
      #expect(model.sidebar.updatedFiles.keys.sorted() == [SampleDiff.document.files[2].path])
      task.cancel()
      await task.value
    }
  }

  /// A reveal while the refresher waits for a change asks it again after the revealed document, so the
  /// next change applies without a refusal or a reload.
  @Test func aRevealRestartsTheWaitWithoutAReload() async {
    let refresher = ScriptedRefresher([
      { _ in
        try await Task.sleep(for: .seconds(1_000))
        throw CancellationError()
      },
      // The next document keeps every row of the revealed one.
      { document in
        var next = document
        next.generation += 1
        return Self.mapping(document, next, document.rows.indices.map { .same($0) })
      },
    ])
    let calls = LockIsolated<[String]>([])
    await run([refresher], calls: calls) { model in
      await eventually("the refresher is waited on") { await refresher.askedAfter == [0] }
      let diff = model.diff!
      let row = diff.document.rows.indices.first {
        diff.document.rows[$0].kind == .collapsed && diff.expansions(forCollapsedRow: $0).count == 3
      }!
      diff.expand(collapsedRow: row, .first(20))
      await eventually("the change after the reveal is applied") { await refresher.askedAfter == [0, 1, 2] }
      #expect(diff.document.generation == 2)
      #expect(diff.document.revealedLines.isEmpty == false)
    }
    #expect(calls.value == ["refresher", "document"])
  }

  /// The layout applies to the window's diff, and later documents keep it.
  @Test func theLayoutAppliesToTheDiffAndSurvivesAReload() async {
    let refresher = ScriptedRefresher([])
    await run([refresher]) { model in
      await eventually("the first document loads") { model.diff != nil }
      #expect(model.layout == .sideBySide)
      model.layoutChosen(.unified)
      #expect(model.layout == .unified)
      #expect(model.diff?.isUnified == true)
      await model.reloadButtonTapped()
      #expect(model.diff?.isUnified == true)
      model.layoutChosen(.sideBySide)
      #expect(model.diff?.isUnified == false)
    }
  }

  @Test func aWindowOpensInTheLayoutItIsGiven() async {
    let repository = repository
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in SampleDiff.document(following: following) },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree, layout: .unified)
      await model.load()
      #expect(model.diff?.isUnified == true)
    }
  }

  /// The search field's text searches the active diff, and the sidebar shows each file's matches.
  @Test func theSearchFieldSearchesTheDiffAndTheSidebarCountsMatches() async {
    let clock = TestClock()
    let repository = repository
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = .sample
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = clock
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let diff = model.diff!
      model.searchText = "let"
      #expect(diff.searchQuery == "let")
      await clock.advance(by: DiffViewModel.searchDelay)
      await eventually("the search finishes") { !diff.isSearching }
      #expect(diff.searchMatches.count > 1)
      await eventually("hidden lines are counted") { !diff.isCountingHidden }
      #expect(model.searchMatchCounts.values.reduce(0) { $0 + $1.shown } == diff.searchMatches.count)
      #expect(model.searchMatchCounts.values.reduce(0) { $0 + $1.hidden } == diff.hiddenMatches.values.reduce(0, +))
      let files = diff.matchCountsByFile.count
      #expect(model.searchSummary?.contains(" in \(files == 1 ? "1 file" : "\(files) files")") == true)

      model.findRequested()
      #expect(model.isSearchFieldFocused)
      let current = diff.currentMatch
      model.searchSubmitted()
      #expect(!model.isSearchFieldFocused)
      #expect(diff.currentMatch != current)

      // Done in the find bar ends the search.
      model.findRequested()
      model.searchDone()
      #expect(model.searchText == "" && diff.searchQuery == "")
      #expect(!model.isSearchFieldFocused)
      #expect(model.searchSummary == nil)
      #expect(model.searchMatchCounts.isEmpty)
    }
  }

  /// A range's commits step one at a time, and All Changes goes back.
  @Test func stepsThroughARangesCommits() async throws {
    let repository = repository
    let first = CommitSummary(id: ObjectID(String(repeating: "1", count: 40)), subject: "First", author: "A", date: .now)
    let second = CommitSummary(id: ObjectID(String(repeating: "2", count: 40)), subject: "Second", author: "B", date: .now)
    let loaded = LockIsolated<[Comparison]>([])
    try await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in repository }, changedFiles: { _, _ in [] }, commits: { _, _ in [first, second] })
      $0.diff = DiffClient(
        document: { _, comparison, following in
          loaded.withValue { $0.append(comparison) }
          return SampleDiff.document(following: following)
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in ScriptedRefresher([]) }
      $0.continuousClock = TestClock()
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .revision("main..feature"))
      await model.load()
      await eventually("the commits are listed") { model.commits.count == 2 }
      #expect(!model.canGoToPreviousCommit)
      #expect(model.noteRestriction == nil)

      model.nextCommit()
      #expect(model.commitDiff?.commit == first)
      // The note field is off from the start, with the reason the diff gives (issue #76).
      #expect(model.noteRestriction?.contains("Choose All Changes") == true)
      await eventually("the commit loads") { model.commitDiff?.diff != nil }
      #expect(model.activeDiff === model.commitDiff?.diff)
      #expect(model.activeDiff?.allowsComments == false)
      #expect(model.noteRestriction?.contains("Choose All Changes") == true)
      #expect(loaded.value.last == .revision(first.id.rawValue))
      #expect(model.subtitle.hasPrefix("Commit 1111111"))

      model.nextCommit()
      #expect(model.commitDiff?.commit == second)
      #expect(!model.canGoToNextCommit)
      // Show Diff from a commit's diff reloads that commit too.
      await model.generatedFileShown("package-lock.json")
      #expect(loaded.value.last == .revision(second.id.rawValue))
      #expect(model.repository?.shownGeneratedPaths == ["package-lock.json"])
      model.previousCommit()
      model.previousCommit()
      #expect(model.commitDiff == nil)
      #expect(model.activeDiff === model.diff)
      #expect(model.noteRestriction == nil)

      // Cancel in the warning about unsaved comments leaves the commit, where the note field is off.
      model.nextCommit()
      let review = try #require(model.review)
      review.note.text = "Half a note"
      try #require(review.unsavedComments.first).reveal()
      #expect(model.commitDiff == nil)
      #expect(model.noteRestriction == nil)
      #expect(model.isInspectorPresented)
      #expect(review.note.focusRequest == 1)
    }
  }

  /// Show Diff on a generated file reloads with it shown, and later documents keep it shown.
  @Test func showingAGeneratedFileReloadsWithIt() async {
    let documents = LockIsolated<[Set<String>]>([])
    let refreshers = LockIsolated<[Set<String>]>([])
    let repository = repository
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { repository, _, following in
          documents.withValue { $0.append(repository.shownGeneratedPaths) }
          return SampleDiff.document(following: following)
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { repository, _ in
        refreshers.withValue { $0.append(repository.shownGeneratedPaths) }
        return ScriptedRefresher([])
      }
      $0.continuousClock = TestClock()
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      await model.generatedFileShown("package-lock.json")
      await model.generatedFileShown("package-lock.json")
      await model.reloadButtonTapped()
    }
    #expect(documents.value == [[], ["package-lock.json"], ["package-lock.json"]])
    #expect(refreshers.value == [[], ["package-lock.json"]])
  }

  @Test func aFileMatchCountSaysWhatIsHidden() {
    #expect(FileMatchCount(shown: 1).description == "1 match")
    #expect(FileMatchCount(shown: 6, hidden: 2).description == "6 matches, 2 hidden")
    #expect(FileMatchCount(hidden: 3).description == "3 matches in collapsed lines")
  }
}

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
}

import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import Highlighting
import ReviewStore
import Testing

@testable import Diffraction

@MainActor
@Suite struct TrustDecisionTests {
  let token = String(repeating: "ab", count: 32)

  @Test func untrustedLinkNeedsConfirmation() {
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(isTrusted: { _ in false }, trust: { _ in }, redeemHandoff: { _, _ in nil })
    } operation: {
      let coordinator = WindowCoordinator()

      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/r"), canonicalPath: "/r", grant: coordinator.redeem(DiffRequest(repositoryPath: "/r"))) == .confirm)
    }
  }

  @Test func invalidTokenNeedsConfirmation() {
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(isTrusted: { _ in false }, trust: { _ in }, redeemHandoff: { _, _ in nil })
    } operation: {
      let coordinator = WindowCoordinator()
      let request = DiffRequest(repositoryPath: "/r", handoffToken: token)

      #expect(coordinator.decision(for: request, canonicalPath: "/r", grant: coordinator.redeem(request)) == .confirm)
    }
  }

  @Test func validTokenOpensWithoutAsking() {
    let redeemed = LockIsolated<[String]>([])
    let expected = token
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(
        isTrusted: { _ in false }, trust: { _ in },
        redeemHandoff: { token, path in
          redeemed.withValue { $0.append(path) }
          return token == expected && path == "/r" ? Handoff.Grant() : nil
        })
    } operation: {
      let coordinator = WindowCoordinator()
      let request = DiffRequest(repositoryPath: "/r", handoffToken: token)

      #expect(coordinator.decision(for: request, canonicalPath: "/r", grant: coordinator.redeem(request)) == .open)
      #expect(redeemed.value == ["/r"])
    }
  }

  @Test func repositoryOpenedBeforeOpensWithoutAsking() {
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(isTrusted: { $0 == "/r" }, trust: { _ in }, redeemHandoff: { _, _ in nil })
    } operation: {
      let coordinator = WindowCoordinator()

      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/r"), canonicalPath: "/r", grant: coordinator.redeem(DiffRequest(repositoryPath: "/r"))) == .open)
      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/other"), canonicalPath: "/other", grant: coordinator.redeem(DiffRequest(repositoryPath: "/other"))) == .confirm)
    }
  }

  @Test func declinedConfirmationOpensNothing() async {
    let trusted = LockIsolated<[String]>([])
    let directory = NSTemporaryDirectory()
    await withDependencies {
      $0.repositoryTrust = RepositoryTrust(
        isTrusted: { _ in false }, trust: { paths in trusted.withValue { $0 += paths } },
        redeemHandoff: { _, _ in nil })
      $0.trustPrompt = TrustPrompt(confirm: { _ in false })
    } operation: {
      let coordinator = WindowCoordinator()

      await coordinator.requestOpened(DiffRequest(repositoryPath: directory))

      #expect(coordinator.windows.isEmpty)
      #expect(trusted.value.isEmpty)
    }
  }
}

@MainActor
@Suite struct ComparisonWindowModelTests {
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)

  func gitClient() -> GitClient {
    let repository = repository
    return GitClient(
      locateRepository: { _ in repository },
      changedFiles: { _, _ in
        Issue.record("The window lists files from its document")
        return []
      })
  }

  @Test func loadsTheDocumentAndListsItsFilesInOrder() async {
    let calls = LockIsolated(0)
    await withDependencies {
      $0.git = gitClient()
      $0.refresh = RefreshClient.previewValue
      $0.diff = DiffClient(
        document: { _, comparison, _ in
          calls.withValue { $0 += 1 }
          #expect(comparison == .workingTree)
          return SampleDiff.document
        },
        content: { _, _ in throw CancellationError() })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project/Sources", comparison: .workingTree)

      await model.load()

      #expect(model.content == .loaded)
      #expect(calls.value == 1)
      #expect(model.diff?.document.files.count == SampleDiff.document.files.count)
      #expect(model.sidebar.files.map(\.path) == SampleDiff.document.files.map(\.path))
      #expect(model.sidebar.files.first { $0.path == "Notes/todo.txt" }?.status == .untracked)
      #expect(model.title == "project")
      #expect(model.subtitle == "Working Tree against HEAD (main)")
      #expect(model.matches(path: "/work/project", comparison: .workingTree))
      #expect(model.matches(path: "/work/project/Sources", comparison: .workingTree))
      #expect(!model.matches(path: "/work/project", comparison: .staged))
    }
  }

  @Test func gitAndTheDocumentLoadOffTheMainThread() async {
    let threads = LockIsolated<[String: Bool]>([:])
    let repository = repository
    await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in
          threads.withValue { $0["locate"] = Thread.isMainThread }
          return repository
        },
        changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in
          threads.withValue { $0["document"] = Thread.isMainThread }
          return SampleDiff.document(following: following)
        },
        content: { _, _ in throw CancellationError() })
      $0.refresh = RefreshClient.previewValue
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)

      await model.load()

      #expect(model.content == .loaded)
      #expect(threads.value == ["locate": false, "document": false])
    }
  }

  @Test func theSidebarAndTheDiffFollowEachOther() async {
    await withDependencies {
      $0.git = gitClient()
      $0.refresh = RefreshClient.previewValue
      $0.diff = DiffClient(document: { _, _, _ in SampleDiff.document }, content: { _, _ in throw CancellationError() })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let files = SampleDiff.document.files
      #expect(model.selectedFilePath == files[0].path)

      model.sidebarFileSelected(files[3].path)
      #expect(model.selectedFilePath == files[3].path)
      #expect(model.diff?.cursor.map { SampleDiff.document.rows[$0.row].fileIndex } == 3)

      // Moving through the diff moves the sidebar's selection.
      model.diff?.nextFile()
      #expect(model.selectedFilePath == files[4].path)
    }
  }

  @Test func reloadingFollowsTheDocumentOnScreen() async {
    let followed = LockIsolated<[Int?]>([])
    await withDependencies {
      $0.git = gitClient()
      $0.refresh = RefreshClient.previewValue
      $0.diff = DiffClient(
        document: { _, _, following in
          followed.withValue { $0.append(following?.generation) }
          return SampleDiff.document(following: following)
        },
        content: { _, _ in throw CancellationError() })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      await model.load()
      let diff = model.diff
      let firstRows = model.diff?.document.nextRowID

      await model.reloadButtonTapped()

      // The second document continues the first, so its generation and row ids are new.
      #expect(followed.value == [nil, 0])
      #expect(model.diff === diff)
      #expect(model.diff?.document.generation == 1)
      #expect(model.diff?.document.rows.first?.id == firstRows)
      #expect(model.content == .loaded)
    }
  }

  @Test func comparisonsTheClientCannotBuildAreNotSupportedYet() async {
    await withDependencies {
      $0.git = gitClient()
      $0.refresh = RefreshClient.previewValue
      $0.diff = DiffClient(
        document: { _, comparison, _ in throw GitError.unsupportedComparison(comparison) },
        content: { _, _ in throw CancellationError() })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .pullRequest(3))

      await model.load()

      #expect(model.content == .unsupported(.pullRequest(3)))
      #expect(model.subtitle == "Pull Request #3")
      #expect(model.diff == nil)
    }
  }

  @Test func aFailedLoadShowsTheError() async {
    await withDependencies {
      $0.git = gitClient()
      $0.refresh = RefreshClient.previewValue
      $0.diff = DiffClient(
        document: { _, _, _ in throw GitError.commandFailed(arguments: ["diff-index"], status: 128, message: "bad object") },
        content: { _, _ in throw CancellationError() })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)

      await model.load()

      #expect(model.content == .failed("git diff-index failed with status 128: bad object"))
    }
  }

  @Test func missingGitShowsAnErrorNamingIt() async {
    await withDependencies {
      $0.refresh = RefreshClient.previewValue
      $0.git = GitClient(
        locateRepository: { _ in throw GitError.tool(.notFound(.git, searched: ["/usr/bin"])) },
        changedFiles: { _, _ in [] })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)

      await model.load()

      #expect(model.content == .failed("git was not found. Install it, or set its path in Diffraction's settings."))
    }
  }

  @Test func inspectorStartsHidden() {
    let model = ComparisonWindowModel(repositoryPath: "/r", comparison: .workingTree)

    #expect(!model.isInspectorPresented)
    model.inspectorButtonTapped()
    #expect(model.isInspectorPresented)
  }
}

/// A refresher that returns scripted results, then waits until cancelled.
actor ScriptedRefresher: DocumentRefresher {
  typealias Step = @Sendable (DiffDocument) async throws -> DocumentUpdate
  private var steps: [Step]
  private(set) var askedAfter: [Int] = []

  init(_ steps: [Step]) {
    self.steps = steps
  }

  func next(after document: DiffDocument) async throws -> DocumentUpdate {
    askedAfter.append(document.generation)
    guard !steps.isEmpty else {
      try await Task.sleep(for: .seconds(1_000))
      throw CancellationError()
    }
    let step = steps.removeFirst()
    return try await step(document)
  }
}

@MainActor
@Suite struct LiveRefreshTests {
  let repository = Repository(
    topLevel: "/work/project", gitDirectory: "/work/project/.git", commonDirectory: "/work/project/.git",
    head: .branch("main", commit: "abc"), disablesFSMonitor: true)

  /// The next sample document, in which only one file's rows are new; every other row keeps its id.
  nonisolated static func update(changing changed: Int, after previous: DiffDocument, fromGeneration: Int? = nil) -> DocumentUpdate {
    var next = SampleDiff.document(following: previous)
    var fates: [RowFate] = []
    for index in previous.rows.indices {
      if previous.rows[index].fileIndex == changed {
        fates.append(.changed(index))
      } else {
        next.rows[index].id = previous.rows[index].id
        fates.append(.same(index))
      }
    }
    return mapping(previous, next, fates, fromGeneration: fromGeneration)
  }

  /// The next sample document where one file only lost a row: every row keeps its id, and one is gone.
  nonisolated static func update(deletingIn file: Int, after previous: DiffDocument) -> DocumentUpdate {
    var next = SampleDiff.document(following: previous)
    for index in previous.rows.indices { next.rows[index].id = previous.rows[index].id }
    var fates: [RowFate] = previous.rows.indices.map { .same($0) }
    let gone = previous.files[file].rows.upperBound - 1
    fates[gone] = .gone(before: gone - 1, after: nil)
    return mapping(previous, next, fates)
  }

  nonisolated static func mapping(
    _ previous: DiffDocument, _ next: DiffDocument, _ fates: [RowFate], fromGeneration: Int? = nil
  ) -> DocumentUpdate {
    let links = [FileLink?](repeating: nil, count: previous.files.count)
    return DocumentUpdate(
      document: next,
      mapping: RowMapping(
        fromGeneration: fromGeneration ?? previous.generation, toGeneration: next.generation, fates: fates,
        oldLinks: links, newLinks: links))
  }

  /// Runs a window with refreshers made in turn from `refreshers`, then cancels its task.
  func run(
    _ refreshers: [ScriptedRefresher], clock: any Clock<Duration> = TestClock(),
    calls: LockIsolated<[String]> = LockIsolated([]),
    _ body: (ComparisonWindowModel) async -> Void
  ) async {
    let repository = repository
    let made = LockIsolated(0)
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in [] })
      $0.diff = DiffClient(
        document: { _, _, following in
          calls.withValue { $0.append("document") }
          return SampleDiff.document(following: following)
        },
        content: { _, _ in throw CancellationError() })
      $0.highlighter = .preview
      $0.refresh = RefreshClient { _, _ in
        calls.withValue { $0.append("refresher") }
        let index = made.withValue { made in
          defer { made += 1 }
          return made
        }
        return refreshers[min(index, refreshers.count - 1)]
      }
      $0.continuousClock = clock
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)
      let task = Task { await model.task() }
      await body(model)
      task.cancel()
      await task.value
    }
  }

  /// Waits until `condition` holds, as Track A's refresh tests do. The limit only bounds a failing test.
  func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(60)
    while !(await condition()) {
      if ContinuousClock.now >= deadline {
        Issue.record("Timed out waiting until \(what)", sourceLocation: sourceLocation)
        return
      }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test func theRefresherExistsBeforeTheFirstDocumentLoads() async {
    let calls = LockIsolated<[String]>([])
    let refresher = ScriptedRefresher([])
    await run([refresher], calls: calls) { model in
      await eventually("the refresher is asked for an update") { await refresher.askedAfter == [0] }
    }
    #expect(calls.value == ["refresher", "document"])
  }

  @Test func updatesAreAppliedAndTheChangedFileIsMarked() async {
    let clock = TestClock()
    let file = 3
    let refresher = ScriptedRefresher([{ Self.update(changing: file, after: $0) }])
    await run([refresher], clock: clock) { model in
      // Asked after generation 1 means generation 1 was applied.
      await eventually("generation 1 is applied") { await refresher.askedAfter == [0, 1] }
      #expect(model.diff?.document.generation == 1)
      #expect(model.sidebar.updatedFiles.keys.sorted() == [SampleDiff.document.files[file].path])

      await clock.advance(by: ComparisonWindowModel.updateMarkDuration)
      await eventually("the mark clears") { model.sidebar.updatedFiles.isEmpty }
    }
  }

  @Test func aFileThatOnlyLostLinesIsMarked() async {
    let file = 3
    let refresher = ScriptedRefresher([{ Self.update(deletingIn: file, after: $0) }])
    await run([refresher]) { model in
      await eventually("generation 1 is applied") { await refresher.askedAfter == [0, 1] }
      #expect(model.sidebar.updatedFiles.keys.sorted() == [SampleDiff.document.files[file].path])
    }
  }

  /// A refused update's changes are on disk, so the window reloads rather than wait for the next change.
  @Test func aStaleUpdateIsRefusedAndTheWindowReloads() async {
    let calls = LockIsolated<[String]>([])
    let refresher = ScriptedRefresher([
      { Self.update(changing: 0, after: $0, fromGeneration: 9) },
      { Self.update(changing: 0, after: $0) },
    ])
    await run([refresher], calls: calls) { model in
      // Generation 1 is the reload, and 2 the second update, applied.
      await eventually("the second update is applied") { await refresher.askedAfter == [0, 1, 2] }
      #expect(model.diff?.document.generation == 2)
    }
    #expect(calls.value == ["refresher", "document", "document"])
  }

  @Test func repeatedFailuresAreReportedUntilOneSucceeds() async {
    struct GitFailed: Error {}
    let gate = AsyncStream<Void>.makeStream()
    let refresher = ScriptedRefresher([
      { _ in throw GitFailed() }, { _ in throw GitFailed() }, { _ in throw GitFailed() },
      { previous in
        // Held until the test has seen the problem reported.
        for await _ in gate.stream { break }
        return Self.update(changing: 0, after: previous)
      },
    ])
    await run([refresher]) { model in
      await eventually("three failures are reported") { model.liveUpdatesProblem != nil }
      if case .failing = model.liveUpdatesProblem {} else { Issue.record("Expected a failing notice") }

      gate.continuation.yield()
      await eventually("the next update is applied") { await refresher.askedAfter.count == 5 }
      #expect(model.diff?.document.generation == 1)
      #expect(model.liveUpdatesProblem == nil)
    }
  }

  @Test func aFewFailuresAreNotReported() async {
    struct GitFailed: Error {}
    let refresher = ScriptedRefresher([{ _ in throw GitFailed() }, { _ in throw GitFailed() }])
    await run([refresher]) { model in
      await eventually("two failures") { await refresher.askedAfter.count == 3 }
      #expect(model.liveUpdatesProblem == nil)
    }
  }

  @Test func liveUpdatesRecoverAfterTheRepositoryComesBack() async {
    let clock = TestClock()
    let calls = LockIsolated<[String]>([])
    let stopping = ScriptedRefresher([{ _ in throw RefreshError.repositoryMoved }])
    let second = ScriptedRefresher([{ Self.update(changing: 0, after: $0) }])
    await run([stopping, second], clock: clock, calls: calls) { model in
      await eventually("live updates stop") { model.liveUpdatesProblem != nil }
      #expect(model.liveUpdatesProblem == .stopped("The repository was moved or deleted."))

      // The window checks again after the retry interval, makes a new refresher, and reloads.
      await clock.advance(by: ComparisonWindowModel.retryInterval)
      await eventually("the new refresher's update is applied") { await second.askedAfter.count == 2 }
      #expect(model.liveUpdatesProblem == nil)
    }
    #expect(calls.value == ["refresher", "document", "refresher", "document"])
  }

  @Test func tryAgainRestartsLiveUpdatesAtOnce() async {
    let stopping = ScriptedRefresher([{ _ in throw RefreshError.watcherStopped }])
    let second = ScriptedRefresher([])
    await run([stopping, second]) { model in
      await eventually("live updates stop") { model.liveUpdatesProblem != nil }

      await model.liveUpdatesRetryTapped()

      #expect(model.liveUpdatesProblem == nil)
    }
  }
}

@MainActor
@Suite struct SidebarModelTests {
  @Test func groupsByDirectoryInDocumentOrder() {
    let model = SidebarModel()
    model.repositoryName = "project"
    model.files = [
      SidebarFile(path: "README.md", status: .modified),
      SidebarFile(path: "Sources/Git/b.swift", status: .modified),
      SidebarFile(path: "Sources/App/a.swift", status: .added),
      SidebarFile(path: "Sources/Git/a.swift", status: .untracked),
    ]

    #expect(model.groups.map(\.directory) == ["", "Sources/Git", "Sources/App"])
    #expect(model.groups[1].files.map(\.path) == ["Sources/Git/b.swift", "Sources/Git/a.swift"])
    #expect(model.title(for: model.groups[0]) == "project")
    #expect(model.summary == "4 changed files, 1 untracked")
  }

  func filesWithCounts() -> SidebarModel {
    let model = SidebarModel()
    model.repositoryName = "project"
    model.files = [
      SidebarFile(path: "Makefile", status: .modified, counts: LineCounts(added: 1, removed: 0), version: "m1"),
      SidebarFile(path: "Sources/App/View.swift", status: .modified, counts: LineCounts(added: 10, removed: 4), version: "v1"),
      SidebarFile(path: "Sources/Git/Diff.swift", status: .added, counts: LineCounts(added: 1_200, removed: 0), version: "d1"),
      SidebarFile(path: "docs/guide.MD", status: .modified, counts: LineCounts(added: 2, removed: 2), version: "g1"),
      SidebarFile(path: "logo.png", status: .modified, kind: "Binary", version: "l1"),
    ]
    return model
  }

  @Test func theSummaryTotalsTheLinesOfTextFiles() {
    let model = filesWithCounts()
    #expect(model.summary == "5 changed files, +1,213 \u{2212}6")
    #expect(model.filterSummary == nil)
  }

  @Test func filtersByNameAndType() {
    let model = filesWithCounts()
    model.filterText = "SOURCES/"
    #expect(model.visibleFiles.map(\.path) == ["Sources/App/View.swift", "Sources/Git/Diff.swift"])
    #expect(model.groups.map(\.directory) == ["Sources/App", "Sources/Git"])
    #expect(model.filterSummary == "Showing 2 of 5")
    model.filterText = ""
    // Types are extensions in lower case, or the name of a file without one.
    // Most common first, then by name.
    #expect(model.types.map(\.type) == ["swift", "Makefile", "md", "png"])
    model.toggleType("swift")
    model.toggleType("md")
    #expect(model.visibleFiles.map(\.path) == ["Sources/App/View.swift", "Sources/Git/Diff.swift", "docs/guide.MD"])
    model.filterText = "guide"
    #expect(model.visibleFiles.map(\.path) == ["docs/guide.MD"])
    model.clearFilter()
    #expect(model.visibleFiles.count == 5)
    // The totals always count every file.
    model.filterText = "zzz"
    #expect(model.summary.hasPrefix("5 changed files"))
  }

  @Test func theTreeNestsEveryFolderInFileOrder() {
    let model = filesWithCounts()
    // Only the arrangement on screen is built.
    #expect(model.tree.isEmpty && !model.groups.isEmpty)
    model.showsFullTree = true
    #expect(model.groups.isEmpty)
    let tree = model.tree
    #expect(tree.map(\.name) == ["Makefile", "Sources", "docs", "logo.png"])
    let sources = tree[1]
    #expect(sources.id == "Sources/" && sources.file == nil)
    #expect(sources.children?.map(\.name) == ["App", "Git"])
    #expect(sources.children?[0].children?.map(\.id) == ["Sources/App/View.swift"])
  }

  @Test func aViewedMarkShowsOnlyAtTheVersionItWasMadeAt() {
    let model = filesWithCounts()
    model.viewedVersions = ["Makefile": "m1", "logo.png": "old"]
    // Marks show only in a sidebar that keeps them.
    #expect(!model.isViewed(model.files[0]))
    model.showsViewedMarks = true
    #expect(model.isViewed(model.files[0]))
    #expect(!model.isViewed(model.files[4]))
    #expect(model.viewedCount == 1)
  }
}

@Suite struct CommandLineToolInstallerTests {
  let root: URL
  let installer: CommandLineToolInstaller

  init() throws {
    root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("InstallerTests-\(UUID().uuidString)")
    let tool = root.appendingPathComponent("Diffraction.app/Contents/Helpers/diffraction")
    try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    installer = CommandLineToolInstaller(bundledTool: tool, installDirectory: root.appendingPathComponent("bin"))
  }

  @Test func installsALinkAndReplacesAnOldOne() throws {
    #expect(installer.status == .notInstalled)

    try installer.install()
    #expect(installer.status == .installed)

    try FileManager.default.removeItem(at: installer.link)
    try FileManager.default.createSymbolicLink(atPath: installer.link.path, withDestinationPath: "/elsewhere/diffraction")
    #expect(installer.status == .linkedElsewhere("/elsewhere/diffraction"))

    try installer.install()
    #expect(installer.status == .installed)
  }

  @Test func neverReplacesARealFile() throws {
    try FileManager.default.createDirectory(at: installer.installDirectory, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: installer.link)

    #expect(installer.status == .blocked)
    #expect(throws: CommandLineToolInstaller.Failure.self) { try installer.install() }
    #expect(try Data(contentsOf: installer.link) == Data("mine".utf8))
  }
}

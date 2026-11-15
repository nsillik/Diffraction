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
      $0.repositoryTrust = RepositoryTrust(isTrusted: { _ in false }, trust: { _ in }, redeemHandoff: { _, _ in false })
    } operation: {
      let coordinator = WindowCoordinator()

      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/r"), canonicalPath: "/r") == .confirm)
    }
  }

  @Test func invalidTokenNeedsConfirmation() {
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(isTrusted: { _ in false }, trust: { _ in }, redeemHandoff: { _, _ in false })
    } operation: {
      let coordinator = WindowCoordinator()
      let request = DiffRequest(repositoryPath: "/r", handoffToken: token)

      #expect(coordinator.decision(for: request, canonicalPath: "/r") == .confirm)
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
          return token == expected && path == "/r"
        })
    } operation: {
      let coordinator = WindowCoordinator()
      let request = DiffRequest(repositoryPath: "/r", handoffToken: token)

      #expect(coordinator.decision(for: request, canonicalPath: "/r") == .open)
      #expect(redeemed.value == ["/r"])
    }
  }

  @Test func repositoryOpenedBeforeOpensWithoutAsking() {
    withDependencies {
      $0.repositoryTrust = RepositoryTrust(isTrusted: { $0 == "/r" }, trust: { _ in }, redeemHandoff: { _, _ in false })
    } operation: {
      let coordinator = WindowCoordinator()

      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/r"), canonicalPath: "/r") == .open)
      #expect(coordinator.decision(for: DiffRequest(repositoryPath: "/other"), canonicalPath: "/other") == .confirm)
    }
  }

  @Test func declinedConfirmationOpensNothing() async {
    let trusted = LockIsolated<[String]>([])
    let directory = NSTemporaryDirectory()
    await withDependencies {
      $0.repositoryTrust = RepositoryTrust(
        isTrusted: { _ in false }, trust: { paths in trusted.withValue { $0 += paths } },
        redeemHandoff: { _, _ in false })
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
  typealias Step = @Sendable (DiffDocument) throws -> DocumentUpdate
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
    return try steps.removeFirst()(document)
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
    let links = [FileLink?](repeating: nil, count: previous.files.count)
    return DocumentUpdate(
      document: next,
      mapping: RowMapping(
        fromGeneration: fromGeneration ?? previous.generation, toGeneration: next.generation, fates: fates,
        oldLinks: links, newLinks: links))
  }

  func run(
    _ refresher: ScriptedRefresher, clock: any Clock<Duration> = ImmediateClock(),
    calls: LockIsolated<[String]> = LockIsolated([]),
    _ body: (ComparisonWindowModel) async -> Void
  ) async {
    let repository = repository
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
        return refresher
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

  func eventually(_ condition: () -> Bool) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
  }

  @Test func theRefresherExistsBeforeTheFirstDocumentLoads() async {
    let calls = LockIsolated<[String]>([])
    await run(ScriptedRefresher([]), calls: calls) { model in
      await eventually { model.content == .loaded }
    }
    #expect(calls.value == ["refresher", "document"])
  }

  @Test func updatesAreAppliedAndTheChangedFileIsMarked() async {
    let clock = TestClock()
    let file = 3
    let refresher = ScriptedRefresher([{ Self.update(changing: file, after: $0) }])
    await run(refresher, clock: clock) { model in
      await eventually { model.diff?.document.generation == 1 }
      #expect(model.diff?.document.generation == 1)
      let path = SampleDiff.document.files[file].path
      #expect(model.sidebar.updatedFiles.keys.sorted() == [path])

      await clock.advance(by: ComparisonWindowModel.updateMarkDuration)
      await eventually { model.sidebar.updatedFiles.isEmpty }
      #expect(model.sidebar.updatedFiles.isEmpty)
    }
    #expect(await refresher.askedAfter == [0, 1])
  }

  @Test func aStaleUpdateIsRefusedAndTheLoopGoesOn() async {
    let refresher = ScriptedRefresher([
      { Self.update(changing: 0, after: $0, fromGeneration: 9) },
      { Self.update(changing: 0, after: $0) },
    ])
    await run(refresher) { model in
      await eventually { model.diff?.document.generation == 1 }
      #expect(model.diff?.document.generation == 1)
    }
    #expect(await refresher.askedAfter == [0, 0, 1])
  }

  @Test func aFailedJobIsSkippedAndTheNextChangeApplies() async {
    struct GitFailed: Error {}
    let refresher = ScriptedRefresher([
      { _ in throw GitFailed() },
      { Self.update(changing: 0, after: $0) },
    ])
    await run(refresher) { model in
      await eventually { model.diff?.document.generation == 1 }
      #expect(model.diff?.document.generation == 1)
      #expect(model.liveUpdatesProblem == nil)
    }
  }

  @Test func aRefresherThatStopsForGoodIsReported() async {
    let refresher = ScriptedRefresher([{ _ in throw RefreshError.repositoryMoved }])
    await run(refresher) { model in
      await eventually { model.liveUpdatesProblem != nil }
      #expect(model.liveUpdatesProblem == "The repository was moved or deleted.")
    }
    #expect(await refresher.askedAfter == [0])
  }
}

@MainActor
@Suite struct SidebarModelTests {
  @Test func groupsByDirectoryInDocumentOrder() {
    let model = SidebarModel()
    model.repositoryName = "project"
    model.files = [
      ChangedFile(path: "README.md", status: .modified),
      ChangedFile(path: "Sources/Git/b.swift", status: .modified),
      ChangedFile(path: "Sources/App/a.swift", status: .added),
      ChangedFile(path: "Sources/Git/a.swift", status: .untracked),
    ]

    #expect(model.groups.map(\.directory) == ["", "Sources/Git", "Sources/App"])
    #expect(model.groups[1].files.map(\.path) == ["Sources/Git/b.swift", "Sources/Git/a.swift"])
    #expect(model.title(for: model.groups[0]) == "project")
    #expect(model.summary == "4 changed files, 1 untracked")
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

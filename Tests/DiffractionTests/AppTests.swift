import ConcurrencyExtras
import Dependencies
import Foundation
import Git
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

  @Test func loadsChangedFiles() async {
    let files = [
      ChangedFile(path: "a.swift", status: .modified), ChangedFile(path: "Sources/b.swift", status: .untracked),
    ]
    await withDependencies {
      $0.git = GitClient(locateRepository: { _ in repository }, changedFiles: { _, _ in files })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project/Sources", comparison: .workingTree)

      await model.task()

      #expect(model.content == .loaded)
      #expect(model.sidebar.files == files)
      #expect(model.title == "project")
      #expect(model.subtitle == "Working Tree against HEAD (main)")
      #expect(model.matches(path: "/work/project", comparison: .workingTree))
      #expect(model.matches(path: "/work/project/Sources", comparison: .workingTree))
      #expect(!model.matches(path: "/work/project", comparison: .staged))
    }
  }

  @Test func otherComparisonsAreNotSupportedYet() async {
    await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in repository },
        changedFiles: { _, _ in
          Issue.record("Should not list files")
          return []
        })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .pullRequest(3))

      await model.task()

      #expect(model.content == .unsupported(.pullRequest(3)))
      #expect(model.subtitle == "Pull Request #3")
    }
  }

  @Test func missingGitShowsAnErrorNamingIt() async {
    await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in throw GitError.tool(.notFound(.git, searched: ["/usr/bin"])) },
        changedFiles: { _, _ in [] })
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/project", comparison: .workingTree)

      await model.task()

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

@MainActor
@Suite struct SidebarModelTests {
  @Test func groupsByDirectoryWithRootFirst() {
    let model = SidebarModel()
    model.repositoryName = "project"
    model.files = [
      ChangedFile(path: "Sources/Git/b.swift", status: .modified),
      ChangedFile(path: "README.md", status: .modified),
      ChangedFile(path: "Sources/App/a.swift", status: .added),
      ChangedFile(path: "Sources/Git/a.swift", status: .untracked),
    ]

    #expect(model.groups.map(\.directory) == ["", "Sources/App", "Sources/Git"])
    #expect(model.groups[2].files.map(\.path) == ["Sources/Git/a.swift", "Sources/Git/b.swift"])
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

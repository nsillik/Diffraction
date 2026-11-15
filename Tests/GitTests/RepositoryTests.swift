import Foundation
import Testing

@testable import Git

@Suite struct LocateRepositoryTests {
  @Test func findsTopLevelFromSubdirectory() async throws {
    let repo = try await TestRepository()
    try repo.write("Sources/App/main.swift", "print(1)\n")
    try await repo.commitAll()

    let repository = try await repo.locate("Sources/App")

    #expect(repository.topLevel == repo.path)
    #expect(repository.gitDirectory == repo.path + "/.git")
    #expect(repository.commonDirectory == repo.path + "/.git")
    #expect(repository.name == "repo")
    let commit = try await repo.run("rev-parse", "HEAD")
    #expect(repository.head == .branch("main", commit: commit))
  }

  @Test func filePathResolvesToItsFolder() async throws {
    let repo = try await TestRepository()
    try repo.write("README.md", "hi\n")
    try await repo.commitAll()

    let repository = try await repo.locate("README.md")

    #expect(repository.topLevel == repo.path)
  }

  @Test func detachedHead() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let commit = try await repo.run("rev-parse", "HEAD")
    try await repo.run("checkout", "-q", "--detach", "HEAD")

    let repository = try await repo.locate()

    #expect(repository.head == .detached(commit: commit))
    #expect(repository.head.displayName == "detached at \(commit.prefix(8))")
  }

  @Test func unbornBranch() async throws {
    let repo = try await TestRepository()

    let repository = try await repo.locate()

    #expect(repository.head == .branch("main", commit: nil))
  }

  @Test func linkedWorktreeSharesCommonDirectory() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let worktree = repo.root.appendingPathComponent("worktree").path
    try await repo.run("worktree", "add", "-q", "-b", "feature", worktree)

    let repository = try await repo.git.locateRepository(at: worktree)

    #expect(repository.topLevel == worktree)
    #expect(repository.commonDirectory == repo.path + "/.git")
    #expect(repository.gitDirectory == repo.path + "/.git/worktrees/worktree")
    #expect(repository.head.displayName == "feature")
  }

  @Test func folderOutsideARepository() async throws {
    let repo = try await TestRepository()
    let outside = repo.root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

    await #expect(throws: GitError.notARepository(outside.path)) {
      try await repo.git.locateRepository(at: outside.path)
    }
  }

  @Test func missingFolder() async throws {
    let repo = try await TestRepository()
    let missing = repo.root.appendingPathComponent("missing").path

    await #expect(throws: GitError.pathNotFound(missing)) {
      try await repo.git.locateRepository(at: missing)
    }
  }

  @Test func bareRepository() async throws {
    let repo = try await TestRepository()
    let bare = repo.root.appendingPathComponent("bare.git").path
    try await repo.run(["init", "-q", "--bare", bare], in: repo.root.path)

    await #expect(throws: GitError.bareRepository(bare)) {
      try await repo.git.locateRepository(at: bare)
    }
  }

  @Test func insideGitDirectory() async throws {
    let repo = try await TestRepository()
    let gitDirectory = repo.path + "/.git"

    await #expect(throws: GitError.insideGitDirectory(gitDirectory)) {
      try await repo.git.locateRepository(at: gitDirectory)
    }
  }
}

@Suite struct FSMonitorTests {
  @Test func builtInDaemonIsHonoured() async throws {
    let repo = try await TestRepository()
    try await repo.run("config", "core.fsmonitor", "true")

    #expect(try await repo.locate().disablesFSMonitor == false)
  }

  @Test func unsetIsDisabled() async throws {
    let repo = try await TestRepository()

    #expect(try await repo.locate().disablesFSMonitor == true)
  }

  /// A repository's config can name a command as its fsmonitor. Listing changes must not run it.
  @Test func commandPathIsNeverRun() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let marker = repo.root.appendingPathComponent("hook-ran").path
    let hook = repo.root.appendingPathComponent("hook.sh")
    try Data("#!/bin/sh\ntouch '\(marker)'\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await repo.run("config", "core.fsmonitor", hook.path)
    try repo.write("a.txt", "changed\n")

    // Control: without the override, git runs the hook.
    _ = try await repo.git.run(["status"], in: repo.path, disablesFSMonitor: false)
    #expect(FileManager.default.fileExists(atPath: marker))
    try FileManager.default.removeItem(atPath: marker)

    let repository = try await repo.locate()
    let files = try await repo.git.changedFiles(in: repository, comparison: .workingTree)

    #expect(repository.disablesFSMonitor)
    #expect(files.map(\.path) == ["a.txt"])
    #expect(!FileManager.default.fileExists(atPath: marker))
  }
}

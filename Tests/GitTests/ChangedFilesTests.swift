import Foundation
import Testing

@testable import Git

@Suite struct ChangedFilesTests {
  @Test func workingTreeAgainstHead() async throws {
    let repo = try await TestRepository()
    try repo.write("modified.swift", "let a = 1\n")
    try repo.write("deleted.swift", "let b = 2\n")
    try repo.write("Sources/old name.swift", "let c = 3\nlet d = 4\nlet e = 5\n")
    try repo.write(".gitignore", "*.log\nbuild/\n")
    try await repo.commitAll()

    try repo.write("modified.swift", "let a = 2\n")
    try repo.remove("deleted.swift")
    try await repo.run("mv", "Sources/old name.swift", "Sources/new name.swift")
    try repo.write("staged-new.swift", "let f = 6\n")
    try await repo.run("add", "staged-new.swift")
    try repo.write("Sources/untracked é.swift", "let g = 7\n")
    try repo.write("ignored.log", "noise\n")
    try repo.write("build/output.o", "binary\n")

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(
      files == [
        ChangedFile(path: "deleted.swift", status: .deleted),
        ChangedFile(path: "modified.swift", status: .modified),
        ChangedFile(path: "Sources/new name.swift", status: .renamed(from: "Sources/old name.swift", similarity: 100)),
        ChangedFile(path: "Sources/untracked é.swift", status: .untracked),
        ChangedFile(path: "staged-new.swift", status: .added),
      ])
  }

  @Test func cleanWorkingTree() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(files.isEmpty)
  }

  @Test func unbornBranchComparesAgainstEmptyTree() async throws {
    let repo = try await TestRepository()
    try repo.write("staged.txt", "s\n")
    try await repo.run("add", "staged.txt")
    try repo.write("untracked.txt", "u\n")

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(
      files == [
        ChangedFile(path: "staged.txt", status: .added),
        ChangedFile(path: "untracked.txt", status: .untracked),
      ])
  }

  /// A file whose timestamp changed but whose content did not is not a change, and listing changes
  /// must not rewrite the index, which could lock out an agent's `git add`.
  @Test func statDirtyFileIsNotChangedAndIndexIsNotWritten() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try await repo.commitAll()
    let file = repo.path + "/a.txt"
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file)
    let index = repo.path + "/.git/index"
    let before = try Data(contentsOf: URL(fileURLWithPath: index))

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(files.isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: index)) == before)
  }

  @Test func renamesOffShowsDeleteAndAdd() async throws {
    let repo = try await TestRepository()
    try repo.write("old.txt", "one\ntwo\nthree\n")
    try await repo.commitAll()
    try await repo.run("config", "diff.renames", "false")
    try await repo.run("mv", "old.txt", "new.txt")

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(repository.renameDetection == .off)
    #expect(files == [ChangedFile(path: "new.txt", status: .added), ChangedFile(path: "old.txt", status: .deleted)])
  }

  /// A stat-dirty file whose content did change is still listed.
  @Test func statDirtyAndChangedFileIsListed() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "a\n")
    try repo.write("b.txt", "b\n")
    try await repo.commitAll()
    try repo.write("b.txt", "changed\n")
    for name in ["a.txt", "b.txt"] {
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: repo.path + "/" + name)
    }

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(files == [ChangedFile(path: "b.txt", status: .modified)])
  }

  @Test func pathsWithNewlinesSurvive() async throws {
    let repo = try await TestRepository()
    try repo.write("line\nbreak.txt", "x\n")

    let repository = try await repo.locate()
    let files = try await repo.expectGitDirectoryUnchanged {
      try await repo.git.changedFiles(in: repository, comparison: .workingTree)
    }

    #expect(files == [ChangedFile(path: "line\nbreak.txt", status: .untracked)])
  }

  @Test(arguments: [Comparison.staged, .revision("HEAD~1"), .pullRequest(4)])
  func otherComparisonsAreNotSupportedYet(comparison: Comparison) async throws {
    let repo = try await TestRepository()
    let repository = try await repo.locate()

    await #expect(throws: GitError.unsupportedComparison(comparison)) {
      try await repo.git.changedFiles(in: repository, comparison: comparison)
    }
  }
}

@Suite struct RawParsingTests {
  let a = String(repeating: "a", count: 40)
  let z = String(repeating: "0", count: 40)

  @Test func parsesEveryStatus() throws {
    let output = [
      ":000000 100644 \(z) \(a) A", "added",
      ":100644 100644 \(a) \(z) M", "modified",
      ":100644 000000 \(a) \(z) D", "deleted",
      ":100644 120000 \(a) \(z) T", "link",
      ":100644 100644 \(a) \(z) U", "conflict",
      ":100644 100644 \(a) \(a) R087", "old", "new",
      ":100644 100644 \(a) \(a) C100", "source", "copy",
    ].joined(separator: "\0") + "\0"

    let entries = try Git.parseRaw(Data(output.utf8))

    #expect(
      entries.map(\.file) == [
        ChangedFile(path: "added", status: .added),
        ChangedFile(path: "modified", status: .modified),
        ChangedFile(path: "deleted", status: .deleted),
        ChangedFile(path: "link", status: .typeChanged),
        ChangedFile(path: "conflict", status: .unmerged),
        ChangedFile(path: "new", status: .renamed(from: "old", similarity: 87)),
        ChangedFile(path: "copy", status: .copied(from: "source", similarity: 100)),
      ])
    #expect(entries[1].sourceMode == "100644")
    #expect(entries[1].destinationIsWorkingTree)
    #expect(!entries[5].destinationIsWorkingTree)
  }

  @Test func truncatedRenameIsAnError() {
    #expect(throws: GitError.self) {
      try Git.parseRaw(Data(":100644 100644 \(a) \(a) R100\0old\0".utf8))
    }
  }

  @Test func malformedHeaderIsAnError() {
    #expect(throws: GitError.self) {
      try Git.parseRaw(Data("M\0path\0".utf8))
    }
  }

  @Test func emptyOutput() throws {
    #expect(try Git.parseRaw(Data()).isEmpty)
  }

  @Test(arguments: [
    (nil, RenameDetection.renames), ("true", .renames), ("false", .off), ("copies", .copies), ("Copy", .copies),
  ] as [(String?, RenameDetection)])
  func renameSetting(value: String?, detection: RenameDetection) {
    #expect(RenameDetection(configValue: value) == detection)
  }
}

@Suite struct GitEnvironmentTests {
  @Test func pinsLocksPagerAndPath() {
    let git = Git(executable: "/usr/bin/git", pathVariable: "/a:/b")

    let environment = git.environment

    #expect(environment["GIT_OPTIONAL_LOCKS"] == "0")
    #expect(environment["GIT_PAGER"] == "cat")
    #expect(environment["GIT_TERMINAL_PROMPT"] == "0")
    #expect(environment["PATH"] == "/a:/b")
    #expect(environment["GIT_DIR"] == nil)
    #expect(environment["GIT_WORK_TREE"] == nil)
  }
}

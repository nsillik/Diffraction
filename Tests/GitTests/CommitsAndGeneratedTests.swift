import Foundation
import Testing

@testable import Git

/// A range's commits, generated files collapsed to their counts, and untracked folders that replace a deleted
/// file (issue #24).
@Suite struct CommitsAndGeneratedTests {
  // MARK: Commits

  func rangeRepository() async throws -> TestRepository {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll("Start")
    try await repo.run("checkout", "-q", "-b", "feature")
    try repo.write("a.txt", "one\ntwo\n")
    try await repo.commitAll("Second line")
    try repo.write("b.txt", "b\n")
    try await repo.commitAll("Add b")
    try await repo.run("checkout", "-q", "-")
    return repo
  }

  @Test func aRangeListsItsCommitsOldestFirst() async throws {
    let repo = try await rangeRepository()
    let repository = try await repo.locate()
    for revision in ["HEAD..feature", "HEAD...feature"] {
      let resolved = try await repo.git.resolve(.revision(revision), in: repository)
      let commits = try await repo.expectRepositoryUnchanged { try await repo.git.commits(in: resolved, repository: repository) }
      #expect(commits.map(\.subject) == ["Second line", "Add b"], "\(revision)")
      #expect(commits.allSatisfy { !$0.isMerge && !$0.author.isEmpty })
    }
  }

  @Test func aSingleCommitOrTheWorkingTreeHasNoCommitsToStep() async throws {
    let repo = try await rangeRepository()
    let repository = try await repo.locate()
    let commit = try await repo.git.resolve(.revision("feature"), in: repository)
    #expect(try await repo.git.commits(in: commit, repository: repository).isEmpty)
    let workingTree = try await repo.git.resolve(.workingTree, in: repository)
    #expect(try await repo.git.commits(in: workingTree, repository: repository).isEmpty)
  }

  @Test func aMergeIsMarked() async throws {
    let repo = try await rangeRepository()
    try await repo.run("checkout", "-q", "-b", "other")
    try repo.write("c.txt", "c\n")
    try await repo.commitAll("Add c")
    try await repo.run("merge", "-q", "--no-edit", "--no-ff", "feature")
    let repository = try await repo.locate()
    let resolved = try await repo.git.resolve(.revision("HEAD~1..HEAD"), in: repository)
    let commits = try await repo.git.commits(in: resolved, repository: repository)
    #expect(commits.last?.isMerge == true)
    #expect(commits.count == 3)
  }

  // MARK: Generated files

  @Test func lockfilesAndMarkedFilesCollapseToTheirCounts() async throws {
    let repo = try await TestRepository()
    try repo.write("package-lock.json", "{\n}\n")
    try repo.write("gen/schema.py", "x = 1\n")
    try repo.write("vendor/yarn.lock", "a\n")
    try repo.write("src/app.js", "a\n")
    try repo.write(".gitattributes", "gen/** linguist-generated\nvendor/yarn.lock -linguist-generated\n")
    try await repo.commitAll()
    try repo.write("package-lock.json", "{\n  \"a\": 1,\n  \"b\": 2\n}\n")
    try repo.write("gen/schema.py", "x = 2\ny = 3\n")
    try repo.write("vendor/yarn.lock", "b\n")
    try repo.write("src/app.js", "b\n")
    try repo.write("Cargo.lock", "new\n")

    let (document, _) = try await repo.loadChecked()
    #expect(document.file("package-lock.json")?.content == .generated(added: 2, removed: 0))
    #expect(document.file("gen/schema.py")?.content == .generated(added: 2, removed: 1))
    // The attribute overrides the name, either way.
    #expect(document.file("vendor/yarn.lock")?.hunks.count == 1)
    #expect(document.file("src/app.js")?.hunks.count == 1)
    // An untracked lockfile collapses too, and every file keeps its counts.
    #expect(document.file("Cargo.lock")?.content == .generated(added: 1, removed: 0))
    let counts = document.lineCounts()
    let lock = try #require(document.files.firstIndex { $0.path == "package-lock.json" })
    #expect(counts[lock] == LineCounts(added: 2, removed: 0))
    #expect(document.rows[document.files[lock].rows].map(\.kind) == [.fileHeader, .notice])
  }

  @Test func aGeneratedFileTheReaderShowsHasItsDiff() async throws {
    let repo = try await TestRepository()
    try repo.write("Package.resolved", "{\n}\n")
    try await repo.commitAll()
    try repo.write("Package.resolved", "{\n  \"pins\": []\n}\n")
    var repository = try await repo.locate()
    repository.shownGeneratedPaths = ["Package.resolved"]
    let document = try await repo.git.loadDocument(.workingTree, in: repository)
    #expect(document.file("Package.resolved")?.hunks.count == 1)
  }

  /// A range ending at a commit reads that commit's `.gitattributes`, not the working tree's.
  @Test func aRangeUsesItsHeadCommitsAttributes() async throws {
    let repo = try await TestRepository()
    try repo.write("data/table.txt", "a\n")
    try await repo.commitAll("Start")
    try await repo.run("checkout", "-q", "-b", "feature")
    try repo.write("data/table.txt", "b\n")
    try repo.write(".gitattributes", "data/** linguist-generated\n")
    try await repo.commitAll("Regenerate")
    try await repo.run("checkout", "-q", "-")
    // The working tree, on the first branch, has no `.gitattributes`.
    let repository = try await repo.locate()
    let document = try await repo.git.loadDocument(.revision("HEAD..feature"), in: repository)
    #expect(document.file("data/table.txt")?.content == .generated(added: 1, removed: 1))
  }

  // MARK: Issue #24

  @Test(arguments: [false, true])
  func anUntrackedFolderThatReplacesADeletedFileIsListed(stagedDeletion: Bool) async throws {
    let repo = try await TestRepository()
    try repo.write("swap1", "one\n")
    try await repo.commitAll()
    if stagedDeletion {
      try await repo.run("rm", "swap1")
    } else {
      try repo.remove("swap1")
    }
    try repo.write("swap1/inner.txt", "inner\n")
    try repo.write("swap1/nested/deeper.txt", "deeper\n")

    let (document, _) = try await repo.loadChecked()
    #expect(document.files.map(\.path).sorted() == ["swap1", "swap1/inner.txt", "swap1/nested/deeper.txt"])
    #expect(document.file("swap1")?.status == .deleted)
    #expect(document.file("swap1/inner.txt")?.isUntracked == true)
    #expect(document.file("swap1/nested/deeper.txt")?.isUntracked == true)
    // Staged changes leave untracked files out, as always.
    let staged = try await repo.load(.staged)
    #expect(staged.file("swap1/inner.txt") == nil)
  }

  @Test func aCollapsedFolderAfterGitRmIsListedOnce() async throws {
    let repo = try await TestRepository()
    try repo.write("a", "one\n")
    try await repo.commitAll()
    try await repo.run("rm", "a")
    for index in 0...DiffLimits.untrackedDirectoryFiles { try repo.write("a/f\(index)", "x") }

    let document = try await repo.load()
    #expect(document.files.map(\.path).sorted() == ["a", "a/"])
    #expect(document.file("a")?.status == .deleted)
    #expect(document.file("a/")?.isUntracked == true)
  }
}

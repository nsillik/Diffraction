import Foundation
import Testing

@testable import Git

/// The commits the changes since can be counted from, and where one stands after a rebase (issue #74).
@Suite struct CommitStandingTests {
  /// `main`, and `feature` with two commits on it.
  func branch() async throws -> (TestRepository, ResolvedComparison) {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\ntwo\nthree\nfour\nfive\nsix\n")
    try await repo.commitAll("Start")
    try await repo.run("checkout", "-q", "-b", "feature")
    var repository = try await repo.locate()
    repository.pinnedBase = ObjectID(try await repo.run("rev-parse", "HEAD"))
    try repo.write("a.txt", "one\ntwo\nthree\nfour\nfive\nsix, agent\n")
    try await repo.commitAll("Edit a")
    try repo.write("b.txt", "b\n")
    try await repo.commitAll("Add b")
    return (repo, try await repo.git.resolve(.workingTree, in: repository))
  }

  /// Moves `main` on, with an edit near the agent's, so a rebase changes the context around it.
  func moveMain(_ repo: TestRepository) async throws {
    try await repo.run("checkout", "-q", "main")
    try repo.write("a.txt", "one\ntwo\nthree, upstream\nfour\nfive\nsix\n")
    try await repo.commitAll("Upstream")
    try await repo.run("checkout", "-q", "feature")
  }

  @Test func theBranchsCommitsAreListedNewestFirstAndCapped() async throws {
    let (repo, comparison) = try await branch()
    let repository = try await repo.locate()
    let commits = try await repo.expectRepositoryUnchanged {
      try await repo.git.recentCommits(in: comparison, repository: repository)
    }
    #expect(commits.map(\.subject) == ["Add b", "Edit a"])
    let capped = try await repo.git.recentCommits(in: comparison, repository: repository, limit: 1)
    #expect(capped.map(\.subject) == ["Add b"])
    #expect(try await repo.git.commitSummary(of: "feature~1", in: repository).subject == "Edit a")
    await #expect(throws: GitError.unknownRevision("nope")) {
      try await repo.git.commitSummary(of: "nope", in: repository)
    }
  }

  @Test func aRepositoryWithNoCommitsListsNone() async throws {
    let repo = try await TestRepository()
    let repository = try await repo.locate()
    let comparison = try await repo.git.resolve(.workingTree, in: repository)
    #expect(try await repo.git.recentCommits(in: comparison, repository: repository).isEmpty)
  }

  @Test func aRebasedCommitIsFoundByItsCopy() async throws {
    let (repo, comparison) = try await branch()
    let original = try await repo.git.commitSummary(of: "HEAD~1", in: try await repo.locate())
    #expect(try await repo.git.standing(of: original, in: comparison, repository: try await repo.locate()) == .onBranch)

    try await moveMain(repo)
    try await repo.run("rebase", "-q", "main")
    let repository = try await repo.locate()
    let copy = try await repo.git.commitSummary(of: "HEAD~1", in: repository)
    #expect(copy.id != original.id)
    #expect(
      try await repo.git.standing(of: original, in: comparison, repository: repository) == .rewritten(as: copy))

    try await repo.run("reset", "-q", "--hard", "main")
    #expect(
      try await repo.git.standing(of: original, in: comparison, repository: try await repo.locate()) == .notOnBranch)
  }
}

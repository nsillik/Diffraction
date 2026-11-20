import Foundation
import Testing

@testable import Git

/// Finding that a branch moved onto newer upstream commits, and replaying a tree onto them without writing into
/// the repository (issue #60).
@Suite struct RebaseTests {
  /// `main` with one commit, and `feature` checked out from it.
  func repository() async throws -> (TestRepository, fork: ObjectID) {
    let repository = try await TestRepository()
    try repository.write("shared.txt", "one\ntwo\nthree\n")
    try repository.write("agent.txt", "a\n")
    try await repository.commitAll("base")
    let fork = ObjectID(try await repository.run("rev-parse", "HEAD"))
    try await repository.run("checkout", "-q", "-b", "feature")
    return (repository, fork)
  }

  func head(_ repository: TestRepository, _ revision: String = "HEAD") async throws -> ObjectID {
    ObjectID(try await repository.run("rev-parse", revision))
  }

  /// Adds an upstream commit to `main` that changes `path`.
  func upstream(_ repository: TestRepository, _ path: String, _ contents: String) async throws -> ObjectID {
    try await repository.run("checkout", "-q", "main")
    try repository.write(path, contents)
    try await repository.commitAll("upstream")
    let tip = try await head(repository)
    try await repository.run("checkout", "-q", "feature")
    return tip
  }

  /// Loose objects and packs in the repository, which a replay must leave alone.
  func objectCount(_ repository: TestRepository) async throws -> String {
    try await repository.run("count-objects", "-v")
  }

  @Test func nothingMovesWhileMainStaysPut() async throws {
    let (repository, fork) = try await repository()
    try repository.write("agent.txt", "a, edited\n")
    try await repository.commitAll("agent")
    let base = try await head(repository)
    try repository.write("agent.txt", "a, edited again\n")
    try await repository.commitAll("agent again")

    let located = try await repository.locate()
    #expect(try await repository.git.upstreamMove(of: base, in: located) == nil)
    #expect(try await repository.git.upstreamMove(of: fork, in: located) == nil)

    // A squash of the agent's own commits leaves the fork point where it was.
    try await repository.run("reset", "-q", "--soft", fork.rawValue)
    try await repository.run("commit", "-q", "-m", "squashed")
    #expect(try await repository.git.upstreamMove(of: base, in: try await repository.locate()) == nil)
  }

  @Test(arguments: ["rebase", "merge"])
  func aRebaseOrMergeOfMainMovesTheFork(_ how: String) async throws {
    let (repository, fork) = try await repository()
    try repository.write("agent.txt", "a, edited\n")
    try await repository.commitAll("agent")
    let tip = try await upstream(repository, "upstream.txt", "new\n")
    if how == "rebase" {
      try await repository.run("rebase", "-q", "main")
    } else {
      try await repository.run("merge", "-q", "--no-edit", "main")
    }

    let move = try await repository.git.upstreamMove(of: fork, in: try await repository.locate())
    #expect(move == UpstreamMove(upstream: "main", oldFork: fork, newFork: tip))
  }

  @Test func treeChangesListEachPathWithItsNewEntry() async throws {
    let (repository, fork) = try await repository()
    try repository.write("agent.txt", "a, edited\n")
    try repository.remove("shared.txt")
    try repository.write("new.txt", "new\n")
    try await repository.commitAll("agent")
    let located = try await repository.locate()
    let changes = try await repository.git.treeChanges(from: fork, to: try await head(repository), in: located)
    #expect(changes.map(\.path) == ["agent.txt", "new.txt", "shared.txt"])
    #expect(changes.map { $0.mode } == [.regular, .regular, nil])
    #expect(changes[2].id == nil && changes[0].id != nil)
    #expect(try await repository.git.changedPaths(from: fork, to: try await head(repository), in: located) == [
      "agent.txt", "new.txt", "shared.txt",
    ])
  }

  /// A bare `origin` beside the repository, with `main` pushed to it and `origin/HEAD` set.
  func addOrigin(_ repository: TestRepository) async throws -> String {
    let origin = repository.root.appendingPathComponent("origin.git").path
    try await repository.run(["init", "-q", "--bare", "-b", "main", origin], in: repository.root.path)
    try await repository.run("remote", "add", "origin", origin)
    try await repository.run("push", "-q", "origin", "main")
    try await repository.run("fetch", "-q", "origin")
    try await repository.run("remote", "set-head", "origin", "main")
    return origin
  }

  /// The agent's commit pushed to the upstream branch is still the agent's: a working-tree review on `main` keeps
  /// its base when the agent pushes and commits again.
  @Test func theAgentsCommitPushedUpstreamIsNotUpstreamWork() async throws {
    let repository = try await TestRepository()
    try repository.write("a.txt", "a\n")
    try repository.write("b.txt", "b\n")
    try await repository.commitAll("base")
    let base = try await head(repository)
    _ = try await addOrigin(repository)
    try repository.write("a.txt", "a, agent\n")
    try await repository.commitAll("agent one")
    try await repository.run("push", "-q", "origin", "main")
    try repository.write("b.txt", "b, agent\n")
    try await repository.commitAll("agent two")

    #expect(try await repository.git.upstreamMove(of: base, in: try await repository.locate()) == nil)
  }

  /// The feature branch merged into `origin/main` elsewhere, then fetched, brings the agent's own commits to the
  /// upstream, so the base stays. Other people's commits fetched beside them still count as upstream work only
  /// once the agent's are not among them.
  @Test func theAgentsBranchMergedUpstreamIsNotUpstreamWork() async throws {
    let (repository, fork) = try await repository()
    let origin = try await addOrigin(repository)
    try repository.write("agent.txt", "a, agent\n")
    try await repository.commitAll("agent")
    let agentHead = try await head(repository)
    try await repository.run("push", "-q", "origin", "feature")
    // Someone merges the branch on the server.
    let other = repository.root.appendingPathComponent("other").path
    try await repository.run(["clone", "-q", origin, other], in: repository.root.path)
    try await repository.run(["merge", "-q", "--no-ff", "-m", "Merge feature", "origin/feature"], in: other)
    try await repository.run(["push", "-q", "origin", "main"], in: other)
    try await repository.run("fetch", "-q", "origin")

    let located = try await repository.locate()
    #expect(try await repository.git.upstreamMove(of: fork, in: located) == nil)

    // Without the branch's reflog, the HEAD a round was sent at says the same.
    try await repository.run("reflog", "expire", "--expire=now", "--all")
    #expect(try await repository.git.upstreamMove(of: fork, in: located, reviewedHeads: [agentHead]) == nil)
  }

  /// A commit a rebase rewrote is the agent's, though only HEAD's reflog names it.
  @Test func aRebasedCommitIsTheAgentsByHEADsReflog() {
    #expect(Git.rewrittenHere("rebase (pick): agent work"))
    #expect(Git.rewrittenHere("rebase -i (squash): agent work"))
    #expect(!Git.rewrittenHere("rebase (start): checkout main"))
    #expect(!Git.rewrittenHere("rebase (finish): returning to refs/heads/feature"))
    #expect(Git.madeHere("commit (amend): agent work"))
    #expect(!Git.madeHere("pull: Fast-forward"))
  }
}

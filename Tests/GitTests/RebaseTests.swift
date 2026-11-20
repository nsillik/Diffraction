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
}

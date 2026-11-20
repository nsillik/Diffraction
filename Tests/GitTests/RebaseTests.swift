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

  /// A base that was one of the agent's own commits is replayed onto the new fork, as git's rebase made it, and
  /// every object goes into the given folder.
  @Test func aBaseOnTheAgentsCommitsIsReplayedIntoAFolder() async throws {
    let (repository, fork) = try await repository()
    try repository.write("agent.txt", "a, edited\n")
    try await repository.commitAll("agent one")
    let base = try await head(repository)
    try repository.write("agent.txt", "a, edited twice\n")
    try await repository.commitAll("agent two")
    let tip = try await upstream(repository, "shared.txt", "one\ntwo\nthree, upstream\n")
    try await repository.run("rebase", "-q", "main")
    let rebasedBase = try await head(repository, "HEAD~1")
    let located = try await repository.locate()

    let move = try #require(try await repository.git.upstreamMove(of: base, in: located))
    #expect(move.oldFork == fork && move.newFork == tip)
    let before = try await objectCount(repository)
    let folder = repository.root.appendingPathComponent("review-objects", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let replay = try await repository.git.replay(base, from: move.oldFork, onto: move.newFork, in: located, writingInto: folder)
    #expect(replay.conflicts.isEmpty)
    #expect(replay.tree == ObjectID(try await repository.run("rev-parse", "\(rebasedBase.rawValue)^{tree}")))
    let commit = try await repository.git.commit(
      tree: replay.tree, parent: move.newFork, message: "replayed", in: located, writingInto: folder)

    // The repository has no new objects; the folder has them, and a reader of it sees the commit.
    #expect(try await objectCount(repository) == before)
    #expect(!(try FileManager.default.subpathsOfDirectory(atPath: folder.path)).isEmpty)
    var reading = located
    reading.objectDirectories = [folder.path]
    #expect(try await repository.git.treeID(of: commit, in: reading) == replay.tree)
    #expect(try await repository.git.changedPaths(from: move.oldFork, to: move.newFork, in: reading) == ["shared.txt"])
    // Its fork point is the new one, so it does not move again.
    #expect(try await repository.git.upstreamMove(of: commit, in: reading) == nil)
  }

  @Test func aConflictKeepsTheReplayedSide() async throws {
    let (repository, fork) = try await repository()
    try repository.write("shared.txt", "one\ntwo, agent\nthree\n")
    try repository.write("agent.txt", "a, edited\n")
    try await repository.commitAll("agent")
    let base = try await head(repository)
    let tip = try await upstream(repository, "shared.txt", "one\ntwo, upstream\nthree\n")
    let located = try await repository.locate()
    let folder = repository.root.appendingPathComponent("scratch", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let replay = try await repository.git.replay(base, from: fork, onto: tip, in: located, writingInto: folder)
    #expect(replay.conflicts == ["shared.txt"])
    var reading = located
    reading.objectDirectories = [folder.path]
    let shared = try await repository.git.output(["show", "\(replay.tree.rawValue):shared.txt"], in: reading)
    #expect(String(decoding: shared, as: UTF8.self) == "one\ntwo, agent\nthree\n")
    let agent = try await repository.git.output(["show", "\(replay.tree.rawValue):agent.txt"], in: reading)
    #expect(String(decoding: agent, as: UTF8.self) == "a, edited\n")
  }
}

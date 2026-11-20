import Foundation
import Git
import Testing

@testable import ReviewStore

/// After the agent rebases onto newer upstream commits, the review's base moves with it, and the changes since a
/// round leave the upstream's changes out (issue #60).
extension SnapshotTests {
  /// A snapshot request for the working tree against `base`, as a review pinned to it shows it.
  func request(pinnedTo base: ObjectID, reading folders: [URL] = []) async throws -> SnapshotRequest {
    var repository = try await git.locateRepository(at: repositoryPath)
    repository.pinnedBase = base
    repository.objectDirectories = folders.map(\.path)
    let cache = ContentCache()
    let document = try await git.loadDocument(.workingTree, in: repository, cache: cache)
    var texts: [String: FileContent] = [:]
    for file in document.files {
      guard case .text = file.content, let new = file.new, new.blob != file.old?.blob else { continue }
      texts[new.path] = try await git.content(
        ContentRequest(comparison: document.comparison, file: file, side: .new), in: repository, cache: cache)
    }
    return SnapshotRequest(
      document: document, repository: repository, texts: texts, objectDirectory: objects, format: .sha1)
  }

  /// `main` with two files, and `feature` checked out from it, returning the fork.
  func forkedRepository() async throws -> ObjectID {
    _ = try await run("init", "-q", "-b", "main")
    try write("shared.txt", "one\ntwo\nthree\nfour\nfive\n")
    try write("agent.txt", "a\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "base")
    _ = try await run("checkout", "-q", "-b", "feature")
    return ObjectID(try await run("rev-parse", "HEAD"))
  }

  /// Upstream work on `main`: a new file, and an edit to the shared one. The agent's work is committed first.
  func upstreamWork() async throws {
    _ = try await run("checkout", "-q", "main")
    try write("upstream.txt", "theirs\n")
    try write("shared.txt", "one, upstream\ntwo\nthree\nfour\nfive\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "upstream")
    _ = try await run("checkout", "-q", "feature")
  }

  @Test func afterARebaseOnlyTheAgentsChangesShowSinceTheRound() async throws {
    let fork = try await forkedRepository()
    // The agent's work the user reviewed, on the fork.
    try write("agent.txt", "a, reviewed\n")
    try write("shared.txt", "one\ntwo\nthree\nfour\nfive, agent\n")
    let sent = try await RoundSnapshot.capture(try await request(pinnedTo: fork), git: git)
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue,
      base: fork.rawValue)

    // The agent commits, main moves on, and the agent rebases onto it and edits again.
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "agent")
    try await upstreamWork()
    _ = try await run("rebase", "-q", "main")
    try write("agent.txt", "a, reviewed, then edited\n")
    let before = try repositoryObjects()

    // The review's base moves to main's tip, since the review started on the fork.
    let repository = try await git.locateRepository(at: repositoryPath)
    let moved = try #require(try await BaseMoveClient.movedBase(fork, in: repository, git: git, folder: objects))
    #expect(!moved.inReviewFolder)
    #expect(moved.commit == ObjectID(try await run("rev-parse", "main")))
    #expect(moved.move.upstream == "main")

    // The whole review against the new base holds only the agent's changes.
    let current = try await request(pinnedTo: moved.commit)
    #expect(Set(current.document.files.map(\.path)) == ["agent.txt", "shared.txt"])

    let since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: current, roundBase: fork, currentBase: moved.commit), git: git,
      cache: ContentCache())
    #expect(since.document.files.map(\.path) == ["agent.txt"])
    let upstream = try #require(since.upstream)
    #expect(upstream.leftOut)
    #expect(upstream.paths == ["shared.txt", "upstream.txt"])
    #expect(upstream.conflicts.isEmpty)
    #expect(try repositoryObjects() == before)

    // Shown, the upstream's changes come back.
    let shown = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: current, roundBase: fork, currentBase: moved.commit, showsUpstream: true),
      git: git, cache: ContentCache())
    #expect(Set(shown.document.files.map(\.path)) == ["agent.txt", "shared.txt", "upstream.txt"])
    #expect(shown.upstream?.leftOut == false)
    #expect(try repositoryObjects() == before)
  }

  /// A review that started on the agent's own commit keeps that commit's changes out of the review, by a
  /// replayed base written into the review's folder. Where the agent and the upstream changed the same lines,
  /// the changes since keep the round's version and say so.
  @Test func aBaseOnTheAgentsCommitIsReplayedIntoTheReviewsFolder() async throws {
    _ = try await forkedRepository()
    try write("agent.txt", "a, before the review\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "agent, before the review")
    let base = ObjectID(try await run("rev-parse", "HEAD"))
    try write("shared.txt", "one, agent\ntwo\nthree\nfour\nfive\n")
    let sent = try await RoundSnapshot.capture(try await request(pinnedTo: base), git: git)
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue,
      base: base.rawValue)
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "agent, reviewed")
    try await upstreamWork()
    // The upstream changed the same line as the agent; the rebase takes the agent's side.
    _ = try await run("rebase", "-q", "-X", "theirs", "main")
    let before = try repositoryObjects()

    let repository = try await git.locateRepository(at: repositoryPath)
    let moved = try #require(try await BaseMoveClient.movedBase(base, in: repository, git: git, folder: objects))
    #expect(moved.inReviewFolder)
    #expect(try repositoryObjects() == before)

    // The whole review shows the shared file's agent change, not the agent's commit from before the review.
    let current = try await request(pinnedTo: moved.commit, reading: [objects])
    #expect(current.document.files.map(\.path) == ["shared.txt"])

    let since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: current, roundBase: base, currentBase: moved.commit), git: git,
      cache: ContentCache())
    #expect(since.upstream?.conflicts == ["shared.txt"])
    #expect(try repositoryObjects() == before)
  }

  /// The replay is git's own rebase of the tree, merged line by line where both sides changed one file, and
  /// written only into the folder.
  @Test func aReplayMatchesGitsRebaseAndKeepsOursOnAConflict() async throws {
    let fork = try await forkedRepository()
    try write("agent.txt", "a, agent\n")
    try write("shared.txt", "one\ntwo\nthree\nfour\nfive, agent\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "agent")
    let agent = ObjectID(try await run("rev-parse", "HEAD"))
    try await upstreamWork()
    let tip = ObjectID(try await run("rev-parse", "main"))
    _ = try await run("rebase", "-q", "main")
    let rebasedTree = try await run("rev-parse", "HEAD^{tree}")
    let before = try repositoryObjects()
    let repository = try await git.locateRepository(at: repositoryPath)
    var reading = repository
    reading.objectDirectories = [objects.path]
    try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)

    // shared.txt changed on both sides, in different lines, so it merges.
    let replay = try await TreeReplay.replay(
      agent, from: fork, onto: tip, git: git, repository: reading, folder: objects, format: .sha1)
    #expect(replay.conflicts.isEmpty)
    #expect(replay.tree.rawValue == rebasedTree)
    #expect(try repositoryObjects() == before)

    // The same line changed on both sides keeps the agent's file.
    _ = try await run("checkout", "-q", "-b", "clash", fork.rawValue)
    try write("shared.txt", "one, agent\ntwo\nthree\nfour\nfive\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "clash")
    let clash = ObjectID(try await run("rev-parse", "HEAD"))
    let conflicted = try await TreeReplay.replay(
      clash, from: fork, onto: tip, git: git, repository: reading, folder: objects, format: .sha1)
    #expect(conflicted.conflicts == ["shared.txt"])
    let shared = try await git.output(["show", "\(conflicted.tree.rawValue):shared.txt"], in: reading)
    #expect(String(decoding: shared, as: UTF8.self) == "one, agent\ntwo\nthree\nfour\nfive\n")
    let upstream = try await git.output(["show", "\(conflicted.tree.rawValue):upstream.txt"], in: reading)
    #expect(String(decoding: upstream, as: UTF8.self) == "theirs\n")
  }
}

import Foundation
import Git
import Testing

@testable import ReviewStore

/// The changes since a commit rather than a round (issue #74).
extension SnapshotTests {
  private func summary(_ revision: String) async throws -> CommitSummary {
    try await git.commitSummary(of: revision, in: try await git.locateRepository(at: repositoryPath))
  }

  private func since(_ commit: CommitSummary, pinnedTo base: ObjectID, showsUpstream: Bool = false) async throws
    -> ChangesSince
  {
    try await ChangesSince.load(
      ChangesSinceRequest(
        point: .commit(commit), current: try await request(pinnedTo: base), showsUpstream: showsUpstream),
      git: git, cache: ContentCache())
  }

  /// The agent commits twice and leaves an edit uncommitted: the changes since its first commit are the second
  /// and the edit.
  @Test func aCommitIsComparedWithTheWorkingTree() async throws {
    let fork = try await forkedRepository()
    try write("agent.txt", "a, first\n")
    _ = try await run("commit", "-q", "-a", "-m", "first")
    let first = try await summary("HEAD")
    try write("second.txt", "second\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "second")
    try write("shared.txt", "one\ntwo\nthree\nfour\nfive, uncommitted\n")
    try write("untracked.txt", "untracked\n")
    let before = try repositoryObjects()

    let since = try await since(first, pinnedTo: fork)
    #expect(since.document.files.map(\.path) == ["second.txt", "shared.txt", "untracked.txt"])
    #expect(since.standing == .onBranch)
    #expect(since.upstream == nil)
    #expect(try repositoryObjects() == before)
  }

  /// A commit merged with newer upstream commits after it lacks them, so they are left out, as for a round.
  @Test func upstreamCommitsMergedSinceTheCommitAreLeftOut() async throws {
    _ = try await forkedRepository()
    try write("agent.txt", "a, first\n")
    _ = try await run("commit", "-q", "-a", "-m", "first")
    let first = try await summary("HEAD")
    try await upstreamWork()
    _ = try await run("merge", "-q", "--no-edit", "main")
    try write("agent.txt", "a, first, then edited\n")
    let base = ObjectID(try await run("rev-parse", "main"))
    let before = try repositoryObjects()

    let hidden = try await since(first, pinnedTo: base)
    #expect(hidden.document.files.map(\.path) == ["agent.txt"])
    #expect(hidden.upstream?.leftOut == true)
    let shown = try await since(first, pinnedTo: base, showsUpstream: true)
    #expect(Set(shown.document.files.map(\.path)) == ["agent.txt", "shared.txt", "upstream.txt"])
    #expect(try repositoryObjects() == before)
  }

  /// After a rebase or a squash, the commit is replayed onto the upstream's commits, so only the agent's later
  /// changes show.
  @Test func aRewrittenCommitStillShowsOnlyTheAgentsLaterChanges() async throws {
    _ = try await forkedRepository()
    try write("agent.txt", "a, first\n")
    _ = try await run("commit", "-q", "-a", "-m", "first")
    let first = try await summary("HEAD")
    try write("second.txt", "second\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "second")
    try await upstreamWork()
    _ = try await run("rebase", "-q", "main")
    let base = ObjectID(try await run("rev-parse", "main"))

    let rebased = try await since(first, pinnedTo: base)
    #expect(rebased.document.files.map(\.path) == ["second.txt"])
    #expect(rebased.standing == .rewritten(as: try await summary("HEAD~1")))
    #expect(rebased.upstream?.leftOut == true)

    _ = try await run("reset", "-q", "--soft", "main")
    _ = try await run("commit", "-q", "-m", "squashed")
    let squashed = try await since(first, pinnedTo: base)
    #expect(squashed.document.files.map(\.path) == ["second.txt"])
    #expect(squashed.standing == .notOnBranch)
  }

  /// An amended commit keeps its author and date, and what the amendment changed shows: a binary file's content,
  /// and an added line that moved.
  @Test func whatAnAmendmentChangedShowsSinceTheCommit() async throws {
    let fork = try await forkedRepository()
    let image = URL(fileURLWithPath: repositoryPath + "/image.bin")
    try Data([1, 0, 2]).write(to: image)
    try write("shared.txt", "new\none\ntwo\nthree\nfour\nfive\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "first")
    let first = try await summary("HEAD")

    try Data([1, 0, 3]).write(to: image)
    _ = try await run("commit", "-q", "-a", "--amend", "--no-edit")
    let binary = try await since(first, pinnedTo: fork)
    #expect(binary.document.files.map(\.path) == ["image.bin"])
    #expect(binary.standing == .rewritten(as: try await summary("HEAD")))

    try write("shared.txt", "one\ntwo\nthree\nfour\nnew\nfive\n")
    _ = try await run("commit", "-q", "-a", "--amend", "--no-edit")
    let moved = try await since(first, pinnedTo: fork)
    #expect(moved.document.files.map(\.path) == ["image.bin", "shared.txt"])
  }

  /// The review's base is often the agent's own commit. Its work is never taken for the upstream's, whether the
  /// user counts from the upstream branch or from a commit the agent amended.
  @Test func theAgentsCommitsUnderTheBaseAreNeverLeftOut() async throws {
    _ = try await forkedRepository()
    try write("first.txt", "first\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "first")
    let beforeAmend = try await summary("HEAD")
    try write("first.txt", "first, amended\n")
    _ = try await run("commit", "-q", "-a", "--amend", "--no-edit")
    try write("second.txt", "second\n")
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "second")
    let base = ObjectID(try await run("rev-parse", "HEAD"))
    try await upstreamWork()

    let sinceMain = try await since(try await summary("main"), pinnedTo: base)
    #expect(Set(sinceMain.document.files.map(\.path)).isSuperset(of: ["first.txt", "second.txt"]))
    #expect(sinceMain.upstream == nil)

    let sinceAmended = try await since(beforeAmend, pinnedTo: base)
    #expect(sinceAmended.document.files.map(\.path) == ["first.txt", "second.txt"])
    #expect(sinceAmended.upstream == nil)

    // The same once the agent has pushed its commits to the upstream branch.
    _ = try await run("update-ref", "refs/remotes/origin/main", "HEAD")
    let sincePushed = try await since(beforeAmend, pinnedTo: base)
    #expect(sincePushed.document.files.map(\.path) == ["first.txt", "second.txt"])
    #expect(sincePushed.upstream == nil)
  }

  /// A path the round did not keep no longer brings the upstream's changes back after a rebase.
  @Test func anEarlierRoundWithContentNotKeptStillLeavesTheUpstreamOut() async throws {
    let fork = try await forkedRepository()
    try write("agent.txt", "a, reviewed\n")
    try Data([1, 0, 2]).write(to: URL(fileURLWithPath: repositoryPath + "/image.bin"))
    let sent = try await RoundSnapshot.capture(try await request(pinnedTo: fork), git: git)
    let round = Round(
      id: RoundID(1), reviewID: ReviewID(1), number: 1, sentAt: Date(), snapshotTree: sent.tree.rawValue,
      contentNotKept: ["image.bin"], base: fork.rawValue)
    _ = try await run("add", "-A")
    _ = try await run("commit", "-q", "-m", "agent")
    try await upstreamWork()
    _ = try await run("rebase", "-q", "main")
    try write("agent.txt", "a, reviewed, then edited\n")
    let base = ObjectID(try await run("rev-parse", "main"))

    let since = try await ChangesSince.load(
      ChangesSinceRequest(round: round, current: try await request(pinnedTo: base), roundBase: fork, currentBase: base),
      git: git, cache: ContentCache())
    #expect(since.notCompared == ["image.bin"])
    #expect(since.document.files.map(\.path) == ["agent.txt"])
  }
}

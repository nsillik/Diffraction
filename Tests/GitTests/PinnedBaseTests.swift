import Foundation
import Testing

@testable import Git

/// A review pins its base, so a working-tree or staged comparison keeps comparing against it when HEAD
/// moves (see docs/agentic-features.md, "Review model").
@Suite struct PinnedBaseTests {
  @Test func anAgentsCommitChangesNothing() async throws {
    let repository = try await TestRepository()
    try repository.write("a.txt", "one\ntwo\n")
    try await repository.commitAll("base")
    let base = ObjectID(try await repository.run("rev-parse", "HEAD"))
    try repository.write("a.txt", "one\ntwo, edited\n")
    // The agent commits its change.
    try await repository.commitAll("agent")

    var located = try await repository.locate()
    let unpinned = try await repository.git.loadDocument(.workingTree, in: located)
    #expect(unpinned.files.isEmpty)

    located.pinnedBase = base
    let pinned = try await repository.git.loadDocument(.workingTree, in: located)
    #expect(pinned.comparison.base == .commit(base))
    #expect(pinned.files.map(\.path) == ["a.txt"])
    let staged = try await repository.git.loadDocument(.staged, in: located)
    #expect(staged.comparison.base == .commit(base))
    #expect(staged.files.map(\.path) == ["a.txt"])
  }

  @Test func aReviewStartedOnAnUnbornHEADPinsTheEmptyTree() async throws {
    let repository = try await TestRepository()
    try repository.write("a.txt", "new\n")
    var located = try await repository.locate()
    let first = try await repository.git.loadDocument(.workingTree, in: located)
    located.pinnedBase = first.comparison.base.id
    try await repository.commitAll("first")

    let pinned = try await repository.git.loadDocument(.workingTree, in: located)
    #expect(pinned.comparison.base == first.comparison.base)
    #expect(pinned.files.map(\.path) == ["a.txt"])
  }

  @Test func aMissingBaseIsAnErrorThatSaysSo() async throws {
    let repository = try await TestRepository()
    try repository.write("a.txt", "one\n")
    try await repository.commitAll("base")
    var located = try await repository.locate()
    let missing = ObjectID(String(repeating: "1", count: 40))
    located.pinnedBase = missing

    await #expect(throws: GitError.pinnedBaseMissing(missing)) {
      try await repository.git.loadDocument(.workingTree, in: located)
    }
  }
}

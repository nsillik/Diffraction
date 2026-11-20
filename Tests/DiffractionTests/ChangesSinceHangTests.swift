import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import ReviewUI
import Testing

@testable import Diffraction

/// Turning on Changes Since hung the app (issue #62): rule 5 loaded every changed file through the review's
/// diff, whose detached view laid out every row for each one. These check that re-anchoring never loads text
/// into the diff for rule 5, gives up on time, and that a comparison gives up too.
extension WindowReviewModelTests {
  static let movedBlock = "let subtotalAmount = 1\nlet discountedPrice = 2\nlet shippingCharge = 3\n"

  /// A thread on a block of `a.swift`, then a refresh that moves the block to `b.swift` and adds an unrelated
  /// `c.swift`, so the thread needs rule 5.
  func threadNeedingRuleFive(
    _ review: WindowReviewModel, _ diff: DiffViewModel, gate: ReadGate? = nil
  ) async throws -> ThreadModel {
    diff.replaceDocument(document(adding: [("a.swift", Self.content(Self.movedBlock))], after: diff))
    _ = await diff.content(file: 0, side: .new)
    diff.commentRequested?(CommentRequest(target: .lines(path: "a.swift", side: .new, lines: 1...3), fileIndex: 0))
    let composer = try #require(review.composers.first)
    composer.text = "Move these."
    await composer.submitTapped()
    await waitUntil { review.threads.count == 1 && review.composers.isEmpty }
    let thread = try #require(review.threads.first)
    readGate.setValue(gate)
    diff.replaceDocument(
      document(
        adding: [
          ("a.swift", Self.content("// moved out\n")), ("b.swift", Self.content("// prices\n" + Self.movedBlock)),
          ("c.swift", Self.content("let unrelated = true\n")),
        ],
        after: diff))
    review.documentDidChange()
    return thread
  }

  @Test func ruleFiveReadsOtherFilesWithoutLoadingThemIntoTheDiff() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let thread = try await threadNeedingRuleFive(review, diff)
    await waitUntil { thread.anchor?.status == .moved }
    #expect(thread.anchor == LineAnchor(status: .moved, lines: 2...4, path: "b.swift"))
    // Only the commented file's text is in the diff. The others were read for rule 5 alone, so the diff's view
    // was never told about them.
    #expect(diff.textStateDescription.filter { !$0.hasPrefix("a.swift") } == [
      "b.swift: new not loaded", "c.swift: new not loaded",
    ])
  }

  @Test func aCommentReAnchoringRunsOutOfTimeForIsTriedAgainAtOnce() async throws {
    let (review, diff) = make()
    let observer = observing(review)
    defer { observer.cancel() }
    let gate = ReadGate(blob: Self.content("// prices\n" + Self.movedBlock).id)
    let thread = try await threadNeedingRuleFive(review, diff, gate: gate)

    // Rule 5 is reading b.swift when the pass's time runs out.
    var started = gate.started.stream.makeAsyncIterator()
    await started.next()
    await clock.advance(by: WindowReviewModel.reanchorBudget + .seconds(1))
    gate.open()
    await waitUntil { thread.isPlacementPending }
    #expect(diff.attachments.isEmpty)

    // The pass hashed b.swift before it stopped, so another follows at once, with time of its own, and places
    // the comment without waiting for a change.
    gate.open(staysOpen: true)
    await waitUntil { thread.anchor?.status == .moved && !thread.isPlacementPending }
    #expect(diff.attachments.map(\.placement) == [.line(path: "b.swift", side: .new, line: 4)])
  }

  @Test func aComparisonThatTakesTooLongStopsAndCanBeTriedAgain() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(headCommit: { nil })
    await waitUntil { review.rounds.count == 1 }

    changesSinceHangs.setValue(true)
    let since = ChangesSinceModel(round: review.rounds[0], repositoryName: "project")
    withTestDependencies { since.reload(review: review) }
    var started = changesSinceStarted.stream.makeAsyncIterator()
    await started.next()
    await clock.advance(by: ChangesSinceModel.timeLimit)
    await waitUntil { since.timedOut && !since.isLoading }
    // The comparison itself was cancelled, not left running.
    var cancelled = changesSinceCancelled.stream.makeAsyncIterator()
    await cancelled.next()
    #expect(since.diff == nil)
    #expect(since.problem == nil)
    #expect(since.notes.last == "Comparing took longer than 20 seconds, so it stopped. Try again, or show the whole review.")

    // It does not compare again by itself, such as after a refresh.
    withTestDependencies { since.reload(review: review) }
    #expect(!since.isLoading)
    #expect(changesSinceRequests.value.count == 1)

    // Try Again compares again, with no time limit, since the reader asked for it.
    withTestDependencies { since.tryAgain(review: review) }
    await started.next()
    await clock.advance(by: ChangesSinceModel.timeLimit + .seconds(60))
    #expect(since.isLoading)
    #expect(!since.timedOut)
    since.stop()
    await cancelled.next()

    // A comparison that finishes shows its diff.
    changesSinceHangs.setValue(false)
    withTestDependencies { since.tryAgain(review: review) }
    await waitUntil { since.diff != nil && !since.isLoading }
    #expect(!since.timedOut)
    #expect(changesSinceRequests.value.count == 3)
    #expect(!since.notes.contains { $0.hasPrefix("Comparing took longer") })
  }

  /// Going back to the whole review stops a comparison nobody will see.
  @Test func leavingChangesSinceStopsTheComparison() async throws {
    sessions.live.setValue([])
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    await review.sendToAgent(headCommit: { nil })
    await waitUntil { review.rounds.count == 1 }

    changesSinceHangs.setValue(true)
    let since = ChangesSinceModel(round: review.rounds[0], repositoryName: "project")
    withTestDependencies { since.reload(review: review) }
    var started = changesSinceStarted.stream.makeAsyncIterator()
    await started.next()
    since.stop()
    var cancelled = changesSinceCancelled.stream.makeAsyncIterator()
    await cancelled.next()
    #expect(!since.isLoading)
    #expect(!since.timedOut)
  }
}

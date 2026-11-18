import ConcurrencyExtras
import Dependencies
import Foundation
@testable import Git
import Highlighting
import Synchronization
import Testing

@testable import DiffViewer

/// Highlighting across refreshes (#49): once the model settles, every side with loaded text is coloured or
/// has the highlighter's final answer, whatever the refreshes did to the batches in between.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct HighlightQueueTests {
  let repository = Repository(
    topLevel: "/r", gitDirectory: "/r/.git", commonDirectory: "/r/.git", head: .branch("main", commit: "abc"),
    disablesFSMonitor: true)

  /// b.swift's new side after an agent's edit.
  static let editedB = Fixture.content("6", lines: ["let b = 10", "let c = 2", "let d = 3"])

  /// A highlighter that answers each batch as scripted, and records the blobs of every batch it is given.
  final class ScriptedHighlighter: Sendable {
    /// Each batch's blobs, in the order the batches were asked for.
    let batches = LockIsolated<[[ObjectID]]>([])
    /// The first request for each of these blobs waits for its gate. The batch's other requests are
    /// answered first.
    private let holds: Mutex<[ObjectID: SearchGate]>
    /// The first request for each of these blobs ends its batch without an answer, breaking the client's
    /// promise of one answer per request.
    private let drops: Mutex<Set<ObjectID>>
    /// These blobs always take too long.
    let timesOut: Set<ObjectID>

    init(holding: [ObjectID: SearchGate] = [:], dropping: Set<ObjectID> = [], timingOut: Set<ObjectID> = []) {
      holds = Mutex(holding)
      drops = Mutex(dropping)
      timesOut = timingOut
    }

    var batchCount: Int { batches.value.count }

    /// Lets every held request through, so no task is left waiting when the test ends.
    func release() {
      for gate in holds.withLock({ $0.values }) { gate.open() }
    }

    var client: HighlightClient {
      HighlightClient(
        language: { path, _ in path.hasSuffix(".swift") ? LanguageID("swift") : nil },
        highlight: { batch in
          self.batches.withValue { $0.append(batch.map(\.key.content)) }
          var held: [(HighlightRequest, SearchGate)] = []
          var dropped = false
          var answered: [HighlightRequest] = []
          for request in batch {
            if let gate = self.holds.withLock({ $0.removeValue(forKey: request.key.content) }) {
              held.append((request, gate))
            } else if self.drops.withLock({ $0.remove(request.key.content) }) != nil {
              dropped = true
            } else {
              answered.append(request)
            }
          }
          let ready = answered
          let waiting = held
          let ends = dropped
          return AsyncStream { continuation in
            let task = Task {
              for request in ready { continuation.yield(self.answer(request)) }
              if !ends {
                for (request, gate) in waiting {
                  await gate.wait()
                  continuation.yield(self.answer(request))
                }
              }
              continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
          }
        })
    }

    private func answer(_ request: HighlightRequest) -> HighlightResult {
      let lineCount = request.content.lineCount
      if timesOut.contains(request.key.content) {
        return HighlightResult(key: request.key, text: .plain(lineCount: lineCount), outcome: .timedOut)
      }
      let lines = (0..<lineCount).map { _ in [StyleRun(start: 0, length: 3, style: .keyword)] }
      return HighlightResult(key: request.key, text: HighlightedText(lines: lines), outcome: .highlighted)
    }
  }

  func makeModel(_ highlighter: ScriptedHighlighter, clock: TestClock<Duration> = TestClock()) -> DiffViewModel {
    var contents = Fixture.contents
    for content in [Self.editedB, RefreshTests.addedFile] { contents[content.id] = content }
    let available = contents
    return withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in Fixture.document },
        content: { _, request in available[request.file.side(request.side)!.blob!]! })
      $0.highlighter = highlighter.client
      $0.continuousClock = clock
    } operation: {
      DiffViewModel(document: Fixture.document, repository: repository)
    }
  }

  /// An update from the fixture, or a document like it, to the fixture with b.swift's new side at another
  /// blob, as after an agent's edit. Every row keeps its place.
  static func update(from previous: DiffDocument, bBlob: ObjectID) -> DocumentUpdate {
    var builder = DiffDocumentBuilder(
      comparison: Fixture.comparison, generation: previous.generation + 1, firstRowID: previous.nextRowID)
    let a = Fixture.document.files[0]
    builder.appendTextFile(
      status: a.status, old: a.old, new: a.new,
      hunks: [
        .init(oldStart: 5, oldCount: 5, newStart: 5, newCount: 4, lines: [.context, .removed, .removed, .added, .context, .context])
      ])
    builder.appendTextFile(
      status: .added, old: nil, new: FileSide(path: "b.swift", mode: .regular, blob: bBlob, lineCount: 3),
      hunks: [.init(oldStart: 0, oldCount: 0, newStart: 1, newCount: 3, lines: [.added, .added, .added])])
    let c = Fixture.document.files[2]
    builder.appendFile(status: c.status, old: c.old, new: c.new, content: c.content)
    let current = builder.build()
    return RefreshTests.mapping(from: previous, to: current, fates: previous.rows.indices.map { .same($0) })
  }

  /// Every side whose text is loaded has the highlighter's answer.
  func expectEverySideAnswered(_ model: DiffViewModel, sourceLocation: SourceLocation = #_sourceLocation) {
    for file in model.document.files.indices {
      for side in DiffSide.allCases {
        let text = model.text(file: file, side: side)
        guard text.content != nil else { continue }
        #expect(text.highlightOutcome != nil, "\(model.document.files[file].path) \(side)", sourceLocation: sourceLocation)
        #expect(text.highlight != nil, "\(model.document.files[file].path) \(side)", sourceLocation: sourceLocation)
      }
    }
  }

  func waitForBatches(_ count: Int, _ highlighter: ScriptedHighlighter) async {
    while highlighter.batchCount < count { await Task.yield() }
  }

  /// The case the user hit: one side's batch runs, the other side's request waits behind it, and a refresh
  /// arrives before the batch ends.
  @Test func aRefreshKeepsTheSideQueuedBehindARunningBatch() async {
    let gate = SearchGate()
    let highlighter = ScriptedHighlighter(holding: [Fixture.oldA.id: gate])
    defer { highlighter.release() }
    let model = makeModel(highlighter)

    await model.ensureText(files: [0], side: .old)
    await waitForBatches(1, highlighter)
    await model.ensureText(files: [1], side: .new)
    #expect(model.text(file: 1, side: .new).content == Fixture.newB)

    #expect(model.apply(RefreshTests.shiftedUpdate(Fixture.document)))
    gate.open()
    await model.settle()

    #expect(model.text(file: 1, side: .old).highlight != nil)
    #expect(model.text(file: 2, side: .new).highlight != nil)
    #expect(highlighter.batches.value == [[Fixture.oldA.id], [Fixture.newB.id]])
    expectEverySideAnswered(model)
  }

  /// A batch left with nothing but text a refresh replaced is stopped, so the new version does not wait
  /// for it. The stopped request is asked again when its text comes back, and the answer it already gave
  /// for another side is kept.
  @Test func aStaleBatchIsStoppedPartwayAndItsTextHighlightedWhenItReturns() async {
    let first = SearchGate()
    let second = SearchGate()
    let highlighter = ScriptedHighlighter(holding: [Fixture.oldA.id: first, Fixture.newB.id: second])
    defer { highlighter.release() }
    let model = makeModel(highlighter)

    // a.swift's old side holds the first batch, so a.swift's new side and b.swift's join the second.
    await model.ensureText(files: [0], side: .old)
    await waitForBatches(1, highlighter)
    await model.ensureText(files: [0, 1], side: .new)
    first.open()
    await waitForBatches(2, highlighter)
    while model.text(file: 0, side: .new).highlight == nil { await Task.yield() }
    #expect(highlighter.batches.value[1].sorted() == [Fixture.newA.id, Fixture.newB.id].sorted())

    // The agent edits b.swift while its first version is still being highlighted.
    let edited = Self.update(from: model.document, bBlob: Self.editedB.id)
    #expect(model.apply(edited))
    await model.ensureText(files: [1], side: .new)
    await model.settle()
    #expect(model.text(file: 1, side: .new).content == Self.editedB)
    expectEverySideAnswered(model)

    // The agent puts b.swift back.
    #expect(model.apply(Self.update(from: model.document, bBlob: Fixture.newB.id)))
    await model.ensureText(files: [1], side: .new)
    await model.settle()

    #expect(model.text(file: 1, side: .new).content == Fixture.newB)
    expectEverySideAnswered(model)
    #expect(
      highlighter.batches.value.dropFirst(2).map { $0 } == [[Self.editedB.id], [Fixture.newB.id]],
      "a.swift's answers are kept through both refreshes")
  }

  /// The window's prefetch gives highlighting 250 ms. A side whose text it loaded but whose colours it cut
  /// off is highlighted after the swap.
  @Test func colouringThePrefetchCutOffFollowsTheSwap() async {
    let gate = SearchGate()
    let highlighter = ScriptedHighlighter(holding: [RefreshTests.addedFile.id: gate])
    defer { highlighter.release() }
    let clock = TestClock()
    let model = makeModel(highlighter, clock: clock)
    model.viewportChanged(visibleRows: 0..<8, readingFile: 0, byUser: true)
    await model.settle()
    let shown = highlighter.batchCount

    // The new file in front is visible, so the prefetch loads it and asks for its colours.
    var update = RefreshTests.shiftedUpdate(Fixture.document)
    update.mapping.fates[1] = .same(1)
    let finished = LockIsolated(false)
    let prefetch = Task {
      await model.prefetch(for: update)
      finished.setValue(true)
    }
    await waitForBatches(shown + 1, highlighter)
    while !finished.value { await clock.advance(by: .milliseconds(250)) }
    await prefetch.value
    #expect(model.apply(update))
    #expect(model.text(file: 0, side: .new).content == RefreshTests.addedFile)

    await model.settle()

    #expect(model.text(file: 0, side: .new).highlight != nil)
    expectEverySideAnswered(model)
  }

  /// A file that takes too long is shown uncoloured, its header says why, and a refresh does not try it
  /// again.
  @Test func aSideThatTimesOutIsFinalAndSaysSo() async {
    let highlighter = ScriptedHighlighter(timingOut: [Fixture.newB.id])
    let model = makeModel(highlighter)
    model.viewportChanged(visibleRows: 0..<14, readingFile: 0, byUser: true)
    await model.settle()

    #expect(model.text(file: 1, side: .new).highlightOutcome == .timedOut)
    #expect(model.text(file: 0, side: .new).highlightOutcome == .highlighted)
    #expect(model.sidesTooSlowToHighlight(file: 1) == [.new])
    #expect(model.sidesTooSlowToHighlight(file: 0) == [])
    expectEverySideAnswered(model)
    let header = FileHeaderContent(
      file: model.document.files[1], fileIndex: 1, stats: FileStats(added: 3),
      tooSlowToHighlight: model.sidesTooSlowToHighlight(file: 1))
    #expect(header.details == ["new side uncoloured, too slow"])
    #expect(header.highlightNote == "new side uncoloured, too slow")
    #expect(header.accessibilityDescription.contains("new side uncoloured, too slow"))
    #expect(
      model.textStateDescription == [
        "a.swift: old highlighted, new highlighted", "b.swift: new uncoloured, timed out", "c.png: no text",
      ])

    let batches = highlighter.batchCount
    #expect(model.apply(RefreshTests.shiftedUpdate(Fixture.document)))
    await model.settle()

    #expect(highlighter.batchCount == batches)
    #expect(model.text(file: 2, side: .new).highlightOutcome == .timedOut)
  }

  /// A client that ends a batch without answering a request breaks its promise, which is reported. The
  /// side is asked for again by the next document, not in a loop.
  @Test func aRequestLeftUnansweredIsAskedForByTheNextDocument() async {
    let highlighter = ScriptedHighlighter(dropping: [Fixture.newB.id])
    let model = makeModel(highlighter)

    await withKnownIssue {
      await model.ensureText(files: [1], side: .new)
      await model.settle()
    }
    #expect(model.text(file: 1, side: .new).highlightOutcome == nil)
    #expect(highlighter.batchCount == 1)

    #expect(model.apply(RefreshTests.shiftedUpdate(Fixture.document)))
    await model.settle()

    #expect(model.text(file: 2, side: .new).highlightOutcome == .highlighted)
    #expect(highlighter.batchCount == 2)
  }

  /// The batch a swap starts colours the files near the viewport first, before the view reports it again.
  @Test func theBatchASwapStartsKeepsTheViewportsOrder() async {
    let gate = SearchGate()
    let highlighter = ScriptedHighlighter(holding: [Fixture.oldA.id: gate])
    defer { highlighter.release() }
    let model = makeModel(highlighter)
    model.prefetchScreens = 0

    await model.ensureText(files: [0], side: .old)
    await waitForBatches(1, highlighter)
    await model.ensureText(files: [0, 1], side: .new)
    // b.swift is on screen, a.swift is not.
    model.viewportChanged(visibleRows: 9..<12, readingFile: 1, byUser: true)

    // The refresh puts a new file in front, so every file moves down one place.
    #expect(model.apply(RefreshTests.shiftedUpdate(Fixture.document)))
    gate.open()
    await model.settle()

    #expect(highlighter.batches.value.dropFirst().first == [Fixture.newB.id, Fixture.newA.id])
    expectEverySideAnswered(model)
  }

  /// A reload without a mapping rebuilds the queue the same way as a live refresh.
  @Test func aReloadKeepsTheSideQueuedBehindARunningBatch() async {
    let gate = SearchGate()
    let highlighter = ScriptedHighlighter(holding: [Fixture.oldA.id: gate])
    defer { highlighter.release() }
    let model = makeModel(highlighter)

    await model.ensureText(files: [0], side: .old)
    await waitForBatches(1, highlighter)
    await model.ensureText(files: [1], side: .new)
    model.replaceDocument(Fixture.document)
    gate.open()
    await model.settle()

    expectEverySideAnswered(model)
    #expect(model.text(file: 1, side: .new).highlight != nil)
  }
}

import AppKit
import ConcurrencyExtras
import Dependencies
import DiffViewer
import Foundation
import Git
import ReviewStore
import Testing

@testable import Diffraction

/// Window › Go to Window… (issue #75).
@MainActor
@Suite struct FuzzyMatchTests {
  func matched(_ query: String, in text: String) -> String? {
    FuzzyMatch(query, in: text).map { match in
      let characters = Array(text)
      return String(characters.indices.map { match.offsets.contains($0) ? characters[$0] : "." })
    }
  }

  @Test func findsATicketNumberAcrossItsDashes() {
    #expect(matched("sw9373", in: "nsillik-sw-9373-list-detail-type") == "........sw.9373.................")
  }

  @Test func prefersPathComponentsAndWordStarts() {
    #expect(matched("gtw", in: "nsillik/go-to-window") == "........g..t..w.....")
    #expect(matched("window", in: "w-i-n-window") == "......window")
    #expect(matched("cwm", in: "ComparisonWindowModel") == "C.........W.....M....")
  }

  @Test func ignoresCaseAndNeedsEveryCharacterInOrder() {
    #expect(matched("MAIN", in: "main") == "main")
    #expect(matched("niam", in: "main") == nil)
    #expect(matched("mainn", in: "main") == nil)
    #expect(matched("", in: "main") == nil)
  }

  @Test func aWholeTextScoresMoreThanAPrefix() throws {
    let whole = try #require(FuzzyMatch("main", in: "main"))
    let prefix = try #require(FuzzyMatch("main", in: "maintenance"))
    #expect(whole.score > prefix.score)
  }
}

@MainActor
@Suite struct GoToWindowModelTests {
  /// Keeps the objects whose identities stand for windows.
  final class Window {}
  let windows = (0..<3).map { _ in Window() }

  func entry(_ index: Int, folder: String, branch: String = "main", session: String? = nil) -> WindowEntry {
    WindowEntry(
      id: ObjectIdentifier(windows[index]), folder: folder, branch: branch, comparison: "Working Tree against HEAD",
      session: session)
  }

  var entries: [WindowEntry] {
    [
      entry(0, folder: "Diffraction"),
      entry(1, folder: "nsillik-sw-9373-list", branch: "nsillik/list-detail"),
      entry(2, folder: "notes", branch: "swift-window", session: "reviewer-4a"),
    ]
  }

  func model(current: Int?, chosen: @escaping (ObjectIdentifier) -> Void = { _ in }) -> GoToWindowModel {
    let entries = entries
    return GoToWindowModel(currentID: current.map { ObjectIdentifier(windows[$0]) }, entries: { entries }, chosen: chosen)
  }

  @Test func returnGoesBackToThePreviousWindow() {
    var chosen: [ObjectIdentifier] = []
    let model = model(current: 0) { chosen.append($0) }

    #expect(model.rows.map(\.entry) == entries)
    model.returnPressed()

    #expect(chosen == [ObjectIdentifier(windows[1])])
  }

  @Test func withNoCurrentWindowTheLatestIsSelected() {
    #expect(model(current: nil).selectedID == ObjectIdentifier(windows[0]))
  }

  @Test func theOnlyWindowIsSelectedThoughItIsCurrent() {
    let only = entries[0]
    let model = GoToWindowModel(currentID: only.id, entries: { [only] }, chosen: { _ in })
    #expect(model.selectedID == only.id)
  }

  @Test func matchesAnyPartAndSelectsTheBest() throws {
    let model = model(current: 0)
    model.query = "sw9373"
    #expect(model.rows.map(\.entry.folder) == ["nsillik-sw-9373-list"])
    model.query = "reviewer"
    #expect(model.rows.map(\.entry.folder) == ["notes"])
    #expect(model.selectedID == ObjectIdentifier(windows[2]))
    #expect(try #require(model.rows.first).matches == [.session: Set(0..<8)])
  }

  @Test func everyWordMustMatch() {
    let model = model(current: 0)
    model.query = "notes swift"
    #expect(model.rows.map(\.entry.folder) == ["notes"])
    model.query = "notes zebra"
    #expect(model.rows.isEmpty)
    #expect(model.selectedID == nil)
  }

  /// A branch read after the query was typed, or a window that closes, changes the rows under the selection.
  @Test func returnChoosesAShownRowAfterTheRowsChange() {
    var current = entries
    var chosen: [ObjectIdentifier] = []
    let model = GoToWindowModel(currentID: nil, entries: { current }, chosen: { chosen.append($0) })
    model.query = "fix-login"
    #expect(model.rows.isEmpty)
    #expect(model.selectedID == nil)

    current[1].branch = "fix-login"
    #expect(model.selectedID == ObjectIdentifier(windows[1]))
    model.returnPressed()

    current[1].branch = "main"
    current[2].branch = "fix-login"
    #expect(model.selectedID == ObjectIdentifier(windows[2]))
    model.returnPressed()

    #expect(chosen == [ObjectIdentifier(windows[1]), ObjectIdentifier(windows[2])])
  }

  /// A better match that appears after the query was typed is selected, unless the user moved the selection.
  @Test func returnOpensTheTopRowUntilTheSelectionMoves() {
    var current = entries
    let model = GoToWindowModel(currentID: nil, entries: { current }, chosen: { _ in })
    current[0].branch = "fix-other-login"
    model.query = "fix-login"
    #expect(model.selectedID == ObjectIdentifier(windows[0]))

    current[1].branch = "fix-login"
    #expect(model.rows.first?.id == ObjectIdentifier(windows[1]))
    #expect(model.selectedID == ObjectIdentifier(windows[1]))

    model.moveSelection(by: 1)
    current[2].branch = "fix-login"
    #expect(model.selectedID == ObjectIdentifier(windows[0]))
  }

  @Test func theSelectionStopsAtEitherEnd() {
    let model = model(current: 0)
    model.moveSelection(by: 1)
    model.moveSelection(by: 1)
    #expect(model.selectedID == ObjectIdentifier(windows[2]))
    for _ in 0..<5 { model.moveSelection(by: -1) }
    #expect(model.selectedID == ObjectIdentifier(windows[0]))
  }
}

@MainActor
@Suite struct WindowEntryTests {
  @Test func aWorktreeNamesItsRepository() {
    let worktree = Repository(
      topLevel: "/work/trees/sw-1", gitDirectory: "/work/Project/.git/worktrees/sw-1",
      commonDirectory: "/work/Project/.git", head: .branch("sw-1", commit: nil), disablesFSMonitor: true)
    #expect(WindowEntry.repositoryName(worktree) == "Project")
    var bare = worktree
    bare.commonDirectory = "/work/Project.git"
    #expect(WindowEntry.repositoryName(bare) == "Project")
    bare.commonDirectory = "/work/Project/.bare"
    #expect(WindowEntry.repositoryName(bare) == "Project")
    var submodule = worktree
    submodule.commonDirectory = "/work/Project/.git/modules/chart.js"
    #expect(WindowEntry.repositoryName(submodule) == "chart.js")
  }

  /// The branch read last shows, whether the window or Go to Window read it.
  @Test func describesTheBranchAndComparison() async {
    let branch = LockIsolated("sw-1")
    await withDependencies {
      $0.git = GitClient(
        locateRepository: { _ in
          Repository(
            topLevel: "/work/trees/sw-1", gitDirectory: "/work/Project/.git/worktrees/sw-1",
            commonDirectory: "/work/Project/.git", head: .branch(branch.value, commit: nil), disablesFSMonitor: true)
        },
        changedFiles: { _, _ in [] })
      $0.refresh = RefreshClient.previewValue
      $0.diff = .sample
    } operation: {
      let model = ComparisonWindowModel(repositoryPath: "/work/trees/sw-1", comparison: .workingTree)
      await model.load()

      let entry = WindowEntry(id: ObjectIdentifier(model), model: model)
      #expect(entry.folder == "sw-1")
      #expect(entry.repository == "Project")
      #expect(entry.branch == "sw-1")
      #expect(entry.comparison == "Working Tree against HEAD")
      #expect(entry.state == nil)

      model.headRead(.branch("read-by-the-panel", commit: nil))
      #expect(WindowEntry(id: ObjectIdentifier(model), model: model).branch == "read-by-the-panel")

      branch.setValue("loaded-since")
      await model.load()
      #expect(WindowEntry(id: ObjectIdentifier(model), model: model).branch == "loaded-since")
    }
  }

  /// The panel keeps inside the screen, such as over a short window at the bottom.
  @Test func thePanelStaysOnScreen() {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let size = NSSize(width: 640, height: 400)
    #expect(GoToWindowPanel.origin(of: size, over: screen, in: screen) == NSPoint(x: 400, y: 420))
    #expect(
      GoToWindowPanel.origin(of: size, over: NSRect(x: 1200, y: 0, width: 640, height: 300), in: screen)
        == NSPoint(x: 800, y: 0))
  }
}

/// The panel's keys, through the search field as AppKit sends them.
@MainActor
@Suite struct GoToWindowPanelTests {
  final class Window {}

  @Test func theFieldHandlesTheKeys() {
    let windows = (0..<3).map { _ in Window() }
    let entries = windows.map { WindowEntry(id: ObjectIdentifier($0), folder: "folder", comparison: "Working Tree") }
    var chosen: [ObjectIdentifier] = []
    let model = GoToWindowModel(currentID: entries[0].id, entries: { entries }, chosen: { chosen.append($0) })
    let panel = GoToWindowPanel(model: model) {}
    let field = NSSearchField()
    let editor = NSTextView()
    func press(_ selector: Selector) -> Bool { panel.control(field, textView: editor, doCommandBy: selector) }

    #expect(press(#selector(NSResponder.moveDown(_:))))
    #expect(press(#selector(NSResponder.insertNewline(_:))))
    #expect(press(#selector(NSResponder.moveUp(_:))))
    #expect(press(#selector(NSResponder.insertNewline(_:))))
    #expect(!press(#selector(NSResponder.moveLeft(_:))))

    #expect(chosen == [entries[2].id, entries[1].id])
  }

  /// A panel the system hid first still says it closed, once, so ⌘K opens it again.
  @Test func aHiddenPanelStillCloses() {
    var dismissals = 0
    let panel = GoToWindowPanel(model: GoToWindowModel(currentID: nil, entries: { [] }, chosen: { _ in })) { dismissals += 1 }
    #expect(!panel.isVisible)

    panel.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
    panel.dismiss()

    #expect(dismissals == 1)
  }
}

/// What a row says about the review.
extension WindowReviewModelTests {
  @Test func goToWindowSaysWhoseTurnItIs() async throws {
    let (review, observer) = try await reviewWithADraft()
    defer { observer.cancel() }
    #expect(WindowEntry.state(of: review) == .openThreads(1))

    await review.sendToAgent { "abc" }
    await waitUntil { review.isWaitingForAgent }
    #expect(WindowEntry.state(of: review) == .waitingForAgent)

    let thread = try #require(review.threads.first)
    _ = try await store.reply(to: thread.id, body: "Which one?", by: .agent(session: nil), setting: nil)
    await waitUntil { !review.isWaitingForAgent }
    #expect(WindowEntry.state(of: review) == .openThreads(1))

    _ = try await store.reply(to: thread.id, body: "Done.", by: .agent(session: nil), setting: .addressed)
    await waitUntil { thread.comment.status == .addressed }
    #expect(WindowEntry.state(of: review) == nil)

    await review.sendToAgent(.approval, notifies: false) { "abc" }
    await waitUntil { review.rounds.count == 2 }
    #expect(WindowEntry.state(of: review) == .approved)
  }
}

extension WindowReviewModelTests {
  /// A window an agent just opened has no review yet, so only Go to Window's listing names its session.
  @Test func aLaunchedSessionIsNamedOnceSessionsAreListed() throws {
    let (review, diff) = make()
    defer { withExtendedLifetime(diff) {} }
    review.sessionLaunched(SessionEnvironment(id: "1a2b3c4d-launched", configDirectory: "/config"))
    let session = try #require(review.session)
    #expect(session.configDirectory == "/config")
    #expect(review.displayName(forSession: session.id) == "Session 1a2b3c4d")
    #expect(review.needsSessionName)

    review.liveSessionsListed([ClaudeSession(id: session.id, pid: 4242, cwd: "/project", name: "list-detail")])

    #expect(review.displayName(forSession: session.id) == "list-detail")
    #expect(!review.needsSessionName)

    // The session ended, so a later listing leaves it out.
    review.liveSessionsListed([])
    #expect(review.displayName(forSession: session.id) == "list-detail")
  }
}

import AppKit
import Dependencies
import DiffViewer
import Git
import OSLog
import ReviewStore
import SwiftUI

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "launch")

@main
struct DiffractionApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  init() {
    @Dependency(\.context) var context
    guard context != .test else { return }
    prepareDependencies {
      // Launched from Finder or the Dock, the app has a minimal PATH, so tools are found through the login shell.
      $0.tools = .loginShell(overrides: { ToolOverrides.current() })
      $0.bootstrapDatabase()
      SampleLaunch.current?.prepare(&$0)
    }
  }

  var body: some Scene {
    Settings {
      SettingsView()
    }
    .commands {
      DiffractionCommands(coordinator: appDelegate.coordinator, textSize: appDelegate.textSize)
    }
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let coordinator = WindowCoordinator()
  let textSize = DiffTextSize()
  private let reviewStoreWatcher = ReviewStoreWatcher()
  private var watchdog: MainThreadWatchdog?
  private var receivedURL = false

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Warm the tool lookup, which reads PATH from the login shell once.
    Task {
      @Dependency(\.tools) var tools
      let environment = await tools.environment()
      for tool in Tool.allCases {
        let result = (try? environment.require(tool)).map { "\($0.path) (\($0.source))" } ?? "not found"
        logger.info("Tool \(tool.rawValue, privacy: .public): \(result, privacy: .public)")
      }
      logger.info("Tool search path from \(String(describing: environment.pathSource), privacy: .public)")
    }
    // A URL arrives after this method, so the launch notification tells a bare launch apart. It is
    // false for a URL launch, but also after some unclean exits, so a launch it calls non-default
    // still offers the panel if no URL arrives within a second.
    let isDefaultLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
    logger.info("Finished launching; default launch: \(isDefaultLaunch)")
    @Dependency(\.context) var context
    guard context != .test else { return }
    // Scratch folders of copies that quit without cleaning up, such as after a crash (issue #27).
    Task.detached(priority: .utility) { ScratchObjects.removeAbandonedFolders() }
    // A hang is logged as it happens, and one the app was quit during is mentioned at the next launch (issue #62).
    let marker = MainThreadWatchdog.marker(in: StoreLocation.standard.directory)
    let previousHang = MainThreadWatchdog.previousHang(at: marker)
    watchdog = MainThreadWatchdog(marker: marker)
    watchdog?.start()
    if let previousHang {
      logger.info("The previous session hung: \(previousHang.activities.joined(separator: "; "), privacy: .public)")
      // From the run loop, not a task: a task's modal alert would hold up the main queue until it is closed.
      RunLoop.main.perform { MainActor.assumeIsolated { MainThreadWatchdog.explain(previousHang) } }
    }
    textSize.start()
    reviewStoreWatcher.start()
    if let output = SampleLaunch.benchmarkOutput, SampleLaunch.current != nil {
      Task { await SampleLaunch.runBenchmark(writingTo: output) }
      return
    }
    if isDefaultLaunch {
      offerToOpenRepositoryIfIdle()
    } else {
      Task {
        try? await Task.sleep(for: .seconds(1))
        offerToOpenRepositoryIfIdle()
      }
    }
  }

  private func offerToOpenRepositoryIfIdle() {
    guard !receivedURL && coordinator.windows.isEmpty else { return }
    if let sample = SampleLaunch.current {
      logger.info("Bare launch with a sample document; opening it")
      coordinator.openSampleWindow(path: sample.windowPath)
      return
    }
    if let path = SampleLaunch.repositoryToOpen {
      logger.info("Bare launch with -DiffractionOpen; opening \(path, privacy: .public)")
      coordinator.openDevelopmentWindow(path: path, comparison: SampleLaunch.comparisonToOpen)
      return
    }
    logger.info("Bare launch; offering to open a repository")
    coordinator.openRepositoryMenuItemSelected()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    logger.info("Received \(urls.count) URL(s)")
    receivedURL = true
    Task {
      for url in urls {
        await coordinator.urlOpened(url)
      }
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    // A scratch folder is deleted with its object, which does not happen at quit.
    ScratchObjects.removeThisProcessFolder()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if !hasVisibleWindows && coordinator.windows.isEmpty {
      coordinator.openRepositoryMenuItemSelected()
    }
    return true
  }
}

struct DiffractionCommands: Commands {
  let coordinator: WindowCoordinator
  let textSize: DiffTextSize
  /// Whether long lines wrap, for every window (see docs/ux.md, "Diff area").
  @AppStorage(LineWrapping.key) private var wrapsLines = false

  var body: some Commands {
    CommandGroup(after: .appSettings) {
      Button("Install Command Line Tool…") {
        Task { await coordinator.installCommandLineToolMenuItemSelected() }
      }
    }
    // One search across the whole diff (see docs/ux.md, "Search").
    CommandGroup(after: .textEditing) {
      let model = coordinator.keyWindowModel
      let diff = model?.activeDiff
      Button("Search Diff\u{2026}") { model?.findRequested() }
        .keyboardShortcut("f")
        .disabled(diff == nil)
      Button("Find Next") { diff?.nextMatch() }
        .keyboardShortcut("g")
        .disabled(diff?.canStepThroughMatches != true)
      Button("Find Previous") { diff?.previousMatch() }
        .keyboardShortcut("g", modifiers: [.command, .shift])
        .disabled(diff?.canStepThroughMatches != true)
    }
    CommandGroup(replacing: .newItem) {
      Button("Open Repository…") {
        coordinator.openRepositoryMenuItemSelected()
      }
      .keyboardShortcut("o")
    }
    CommandGroup(before: .sidebar) {
      Button("Reload") {
        guard let model = coordinator.keyWindowModel else { return }
        Task { await model.reloadButtonTapped() }
      }
      .keyboardShortcut("r")
      .disabled(coordinator.keyWindowModel == nil)
      Button(coordinator.keyWindowModel?.isInspectorPresented == true ? "Hide Inspector" : "Show Inspector") {
        coordinator.keyWindowModel?.inspectorButtonTapped()
      }
      .keyboardShortcut("i", modifiers: [.command, .control])
      .disabled(coordinator.keyWindowModel == nil)
      Divider()
      Toggle(
        "Unified Layout",
        isOn: Binding(
          get: { coordinator.keyWindowModel?.layout == .unified },
          set: { unified in
            guard let model = coordinator.keyWindowModel else { return }
            let layout: DiffDocument.Layout = unified ? .unified : .sideBySide
            model.layoutChosen(layout)
            ComparisonWindowModel.rememberLayout(layout)
          })
      )
      .keyboardShortcut("u", modifiers: [.command, .option])
      .disabled(coordinator.keyWindowModel == nil)
      Toggle(
        "Hide Whitespace Changes",
        isOn: Binding(
          get: { coordinator.keyWindowModel?.ignoresWhitespace ?? false },
          set: { _ in
            guard let model = coordinator.keyWindowModel else { return }
            Task { await model.whitespaceToggled() }
          })
      )
      .disabled(coordinator.keyWindowModel == nil)
      Toggle("Wrap Lines", isOn: $wrapsLines)
        .keyboardShortcut("l", modifiers: [.command, .option])
      // Return does the first on a collapsed row (see docs/ux.md, "Expanding context").
      let diff = coordinator.keyWindowModel?.activeDiff
      let expansions = diff?.collapsedRowAtCursor.map { diff?.expansions(forCollapsedRow: $0) ?? [] } ?? []
      ForEach([ContextExpansion.all, .first(ContextExpansion.step), .last(ContextExpansion.step)], id: \.self) { expansion in
        Button(expansion.title) { diff?.expandAtCursor(expansion) }
          .disabled(!expansions.contains(expansion))
      }
      Divider()
      // The diff's text size, saved as the setting, for every window (see docs/ux.md, "Text size"). The
      // items stay enabled, because SwiftUI does not rebuild this menu between key presses, so a disabled
      // state could go stale; at a limit they beep.
      Button("Bigger") { textSize.bigger() }
        .keyboardShortcut("+")
      Button("Smaller") { textSize.smaller() }
        .keyboardShortcut("-")
      Button("Actual Size") { textSize.actualSize() }
        .keyboardShortcut("0")
      Divider()
    }
    SidebarCommands()
    CommandGroup(before: .windowArrangement) {
      Button("Go to Window…") { coordinator.goToWindowMenuItemSelected() }
        .keyboardShortcut("k")
      Divider()
    }
    CommandMenu("Navigate") {
      let diff = coordinator.keyWindowModel?.activeDiff
      Button("Next Change") { diff?.nextChange() }
        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
        .disabled(diff?.canGoToNextChange != true)
      Button("Previous Change") { diff?.previousChange() }
        .keyboardShortcut(.upArrow, modifiers: [.command, .option])
        .disabled(diff?.canGoToPreviousChange != true)
      Divider()
      Button("Next File") { diff?.nextFile() }
        .keyboardShortcut(.downArrow, modifiers: [.command, .control])
        .disabled(diff?.canGoToNextFile != true)
      Button("Previous File") { diff?.previousFile() }
        .keyboardShortcut(.upArrow, modifiers: [.command, .control])
        .disabled(diff?.canGoToPreviousFile != true)
      Divider()
      // A range's commits, one at a time (see docs/ux.md, "Sidebar").
      let window = coordinator.keyWindowModel
      Button("Next Commit") { window?.nextCommit() }
        .keyboardShortcut("]", modifiers: [.command, .control])
        .disabled(window?.canGoToNextCommit != true)
      Button("Previous Commit") { window?.previousCommit() }
        .keyboardShortcut("[", modifiers: [.command, .control])
        .disabled(window?.canGoToPreviousCommit != true)
      Button("All Changes") { window?.commitSelected(nil) }
        .keyboardShortcut("0", modifiers: [.command, .control])
        .disabled(window?.commitDiff == nil)
    }
    CommandMenu("Review") {
      let model = coordinator.keyWindowModel
      // The diff on screen: the review's, the changes since a round, whose new side takes comments, or a
      // commit's, which says why it takes none (see docs/ux.md, "Adding a comment").
      let diff = model?.activeDiff
      let commenting = model?.review != nil && diff?.allowsComments == true
      // `c` does the same in the diff (see docs/ux.md, "Keyboard"). On a line that cannot take a comment, it
      // says why.
      Button("Comment on Line") { diff?.commentAtCursor() }
        .keyboardShortcut("c", modifiers: [.command, .option])
        .disabled(model?.review == nil || diff?.commentTargetAtCursor == nil)
      Button("Comment on File") {
        if let file = diff?.fileAtCursor { diff?.commentOnFile(file) }
      }
      .keyboardShortcut("c", modifiers: [.command, .option, .shift])
      .disabled(diff?.fileAtCursor == nil || !commenting)
      // `C` does the same in the diff. Both go to the inspector's note field.
      Button("Comment on Review") { model?.review?.commentOnReview() }
        .keyboardShortcut("c", modifiers: [.command, .option, .control])
        .disabled(model?.review == nil || model?.noteRestriction != nil)
      Divider()
      let viewed = model?.viewedTarget.flatMap { path in model?.sidebar.files.first { $0.path == path } }
      Button(viewed.map { model?.sidebar.isViewed($0) == true } == true ? "Mark as Not Viewed" : "Mark as Viewed") {
        if let path = viewed?.path { model?.viewedToggled(path) }
      }
      .keyboardShortcut("v", modifiers: [.command, .option])
      .disabled(viewed == nil || model?.review == nil)
      Divider()
      Button(model?.changesSince == nil ? "Show Changes Since \(model?.changesSinceName ?? "Last Round")" : "Show Whole Review") {
        model?.changesSinceToggled()
      }
      .keyboardShortcut("r", modifiers: [.command, .option])
      .disabled(model?.canShowChangesSince != true)
      // The banner's menu, where the keyboard always reaches it (issue #74).
      Menu("Count Changes From") {
        if let model { ChangesSinceMenuItems(model: model) }
      }
      .disabled(model?.changesSince == nil)
      Divider()
      // ⌥⌘S does what the toolbar's prominent button does, and decides when chosen, since this menu can be
      // stale between key presses.
      let approves = model?.review?.hasFeedback != true
      Button(approves ? "Approve" : "Send to Agent") { Task { await model?.primaryReviewActionTapped() } }
        .keyboardShortcut("s", modifiers: [.command, .option])
        .disabled(approves ? model?.canApprove != true : model?.review?.canSend != true)
      // Menu only: after a send, the toolbar's button waits for something new, and this repeats the prompt.
      Button("Send Again") { Task { await model?.sendAgainTapped() } }
        .disabled(model?.review?.canSendAgain != true)
      // A draft review comment can go with an approval as its note, though Send is the toolbar's action then.
      if !approves, model?.canApprove == true {
        Button("Approve With Note") { Task { await model?.approveTapped() } }
      }
      Button("Approve Without Notifying") { Task { await model?.approveTapped(notifies: false) } }
        .disabled(model?.canApprove != true)
      // A checkpoint: changes since start here, and the agent is told nothing (issue #63).
      Button("Mark as Reviewed") { Task { await model?.markAsReviewedTapped() } }
        .keyboardShortcut("k", modifiers: [.command, .option])
        .disabled(model?.review?.canMarkReviewed != true)
      if model?.review?.undoableCheckpoint != nil {
        Button("Undo Mark as Reviewed") { Task { await model?.undoMarkAsReviewedTapped() } }
      }
      Button("Choose Agent Session…") { Task { await model?.review?.chooseSessionTapped() } }
        .disabled(model?.review?.review == nil)
    }
  }
}

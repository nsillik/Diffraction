import AppKit
import Dependencies
import DiffViewer
import Git
import Observation
import OSLog
import ReviewStore
import SwiftUI

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "windows")

/// Owns one window per comparison, and decides whether a request may open.
@MainActor
@Observable
final class WindowCoordinator {
  enum Decision: Equatable {
    case focus
    case open
    case confirm
  }

  private(set) var windows: [ComparisonWindow] = []
  private(set) var keyWindowModel: ComparisonWindowModel?
  /// The open windows, most recently used first, for Go to Window.
  private(set) var recentWindows: [ComparisonWindow] = []
  /// Go to Window's panel, while it shows.
  @ObservationIgnored private(set) var goToWindowPanel: GoToWindowPanel?

  @ObservationIgnored @Dependency(\.repositoryTrust) var trust
  @ObservationIgnored @Dependency(\.trustPrompt) var trustPrompt
  @ObservationIgnored @Dependency(\.git) var git
  @ObservationIgnored @Dependency(\.agentSessions) var agentSessions

  /// Handles a `diffraction://` URL from the CLI, a web page, or anywhere else.
  func urlOpened(_ url: URL) async {
    do {
      switch try DiffractionURL.parse(url) {
      case let .diff(request):
        await requestOpened(request)
      }
    } catch {
      presentError(title: "Diffraction Cannot Open This Link", message: error.errorDescription ?? "\(error)")
    }
  }

  /// Opens a request from a URL. An untrusted repository needs the user's confirmation, unless the
  /// request carries a valid handoff token from the CLI.
  func requestOpened(_ request: DiffRequest) async {
    let path = canonicalPath(request.repositoryPath)
    let grant = redeem(request)
    let decision = decision(for: request, canonicalPath: path, grant: grant)
    // Only a redeemed token names a session, so a link from elsewhere never chooses where a review goes.
    let session = grant?.session
    logger.info(
      "Request for \(path, privacy: .public) (\(request.comparison.title, privacy: .public)), handoff token: \(request.handoffToken != nil), agent session: \(session != nil), decision: \(String(describing: decision), privacy: .public)"
    )
    switch decision {
    case .focus:
      focusWindow(path: path, comparison: request.comparison, session: session)
    case .open:
      trust.trust([path])
      openWindow(path: path, comparison: request.comparison, session: session)
    case .confirm:
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
        presentError(title: "Diffraction Cannot Open This Link", message: "There is no folder at \(path).")
        return
      }
      guard await trustPrompt.confirm(path) else {
        logger.info("User declined to open \(path, privacy: .public)")
        return
      }
      trust.trust([path])
      openWindow(path: path, comparison: request.comparison)
    }
  }

  /// Uses up the request's handoff token, if it has one, and returns what a valid one carries.
  func redeem(_ request: DiffRequest) -> Handoff.Grant? {
    request.handoffToken.flatMap { trust.redeemHandoff($0, request.repositoryPath) }
  }

  /// The caller redeems the handoff token first, so it is used up even when the window already exists.
  func decision(for request: DiffRequest, canonicalPath path: String, grant: Handoff.Grant?) -> Decision {
    if window(path: path, comparison: request.comparison) != nil { return .focus }
    if grant != nil || trust.isTrusted(path) { return .open }
    return .confirm
  }

  /// A folder the user picked in the open panel is trusted, because the user chose it.
  func folderChosen(_ url: URL) {
    let path = canonicalPath(url.path)
    trust.trust([path])
    if window(path: path, comparison: .workingTree) != nil {
      focusWindow(path: path, comparison: .workingTree)
    } else {
      openWindow(path: path, comparison: .workingTree)
    }
  }

  /// Opens a repository named with `-DiffractionOpen` in development. The person who launched the app chose it,
  /// so it opens without the trust prompt, and is not added to the trusted list, which belongs to the user.
  func openDevelopmentWindow(path: String, comparison: Comparison = .workingTree) {
    openWindow(path: canonicalPath(path), comparison: comparison)
  }

  /// Opens a window for the sample document, which needs no repository or trust (see ``SampleLaunch``).
  func openSampleWindow(path: String) {
    openWindow(path: path, comparison: .workingTree)
  }

  func openRepositoryMenuItemSelected() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Open"
    panel.message = "Choose a git repository to see its working tree against HEAD."
    NSApp.activate()
    // Not modal, so URLs from the CLI are still handled while the panel is open.
    panel.begin { [weak self, panel] response in
      guard response == .OK, let url = panel.url else { return }
      self?.folderChosen(url)
    }
  }

  func installCommandLineToolMenuItemSelected() async {
    let installer = CommandLineToolInstaller.standard
    let alert = NSAlert()
    do {
      try installer.install()
      @Dependency(\.tools) var tools
      let environment = await tools.environment()
      alert.messageText = "Command Line Tool Installed"
      if environment.searchPath.contains(installer.installDirectory.path) {
        alert.informativeText = "diffraction is linked at \(installer.link.path). Run it in a new terminal window."
      } else {
        alert.informativeText = """
          diffraction is linked at \(installer.link.path), but \(installer.installDirectory.path) is not on \
          your PATH. Add this line to your shell profile:

          \(installer.pathExportLine)
          """
      }
    } catch {
      alert.alertStyle = .warning
      alert.messageText = "The Command Line Tool Was Not Installed"
      alert.informativeText = error.errorDescription ?? "\(error)"
    }
    ActivityLog.shared.during("showing an alert", waitsForUser: true) { _ = alert.runModal() }
  }

  // MARK: Windows

  private func window(path: String, comparison: Comparison) -> ComparisonWindow? {
    windows.first { $0.model.matches(path: path, comparison: comparison) }
  }

  private func focusWindow(path: String, comparison: Comparison, session: SessionEnvironment? = nil) {
    guard let window = window(path: path, comparison: comparison) else { return }
    // An agent that runs `diffraction` again for an open window takes the review over.
    if let session { window.model.sessionLaunched(session) }
    logger.info("Focusing window \(window.window.windowNumber) for \(path, privacy: .public)")
    bringForward(window)
  }

  private func bringForward(_ window: ComparisonWindow) {
    if window.window.isMiniaturized { window.window.deminiaturize(nil) }
    window.window.makeKeyAndOrderFront(nil)
    // It may not become key, as when another app keeps the keys.
    windowUsed(window.model)
    NSApp.activate()
  }

  private func openWindow(path: String, comparison: Comparison, session: SessionEnvironment? = nil) {
    let model = ComparisonWindowModel(
      repositoryPath: path, comparison: comparison, layout: ComparisonWindowModel.rememberedLayout)
    if let session { model.sessionLaunched(session) }
    let window = ComparisonWindow(model: model) { [weak self] closed in
      self?.windowClosed(closed)
    } keyChanged: { [weak self] model, isKey in
      guard let self else { return }
      if isKey {
        keyWindowModel = model
        windowUsed(model)
      } else if keyWindowModel === model {
        keyWindowModel = nil
      }
    }
    model.confirmUnsavedComments = { [weak window] prompt in await prompt.ask(on: window?.window) }
    model.otherWindowsUnsavedComments = { [weak self, weak model] key in
      self?.unsavedComments(on: key, outside: model) ?? []
    }
    windows.append(window)
    recentWindows.insert(window, at: 0)
    window.show(cascadingFrom: windows.dropLast().last?.window)
    // A development run drives the first window (see DevelopmentDriver).
    if DevelopmentDriver.script != nil, windows.count == 1 {
      Task { await DevelopmentDriver.run(in: window.window, model: model, coordinator: self) }
    }
    logger.info("Opened window \(window.window.windowNumber) for \(path, privacy: .public); \(self.windows.count) open")
    NSApp.activate()
  }

  /// The unsaved comments of the windows on a review other than one, each brought forward when revealed.
  private func unsavedComments(on key: ReviewKey, outside model: ComparisonWindowModel?) -> [WindowReviewModel.UnsavedComment] {
    windows.filter { $0.model !== model && $0.model.review?.key == key }.flatMap { other in
      (other.model.review?.unsavedComments ?? []).map { comment in
        var comment = comment
        let reveal = comment.reveal
        comment.reveal = { [weak other] in
          other?.window.makeKeyAndOrderFront(nil)
          reveal()
        }
        return comment
      }
    }
  }

  private func windowClosed(_ window: ComparisonWindow) {
    windows.removeAll { $0 === window }
    recentWindows.removeAll { $0 === window }
    if keyWindowModel === window.model { keyWindowModel = nil }
  }

  private func windowUsed(_ model: ComparisonWindowModel) {
    guard let index = recentWindows.firstIndex(where: { $0.model === model }) else { return }
    recentWindows.insert(recentWindows.remove(at: index), at: 0)
  }

  /// Window › Go to Window…, which closes the panel if it shows.
  func goToWindowMenuItemSelected() {
    if let goToWindowPanel {
      goToWindowPanel.dismiss()
      return
    }
    let current = recentWindows.first { $0.window === NSApp.mainWindow }
    let model = GoToWindowModel(currentID: current.map(ObjectIdentifier.init)) { [weak self] in
      guard let self else { return [] }
      return recentWindows.map { WindowEntry(id: ObjectIdentifier($0), model: $0.model) }
    } chosen: { [weak self] id in
      guard let self else { return }
      goToWindowPanel?.dismiss()
      if let window = windows.first(where: { ObjectIdentifier($0) == id }) { bringForward(window) }
    }
    let panel = GoToWindowPanel(model: model) { [weak self] in self?.goToWindowPanel = nil }
    goToWindowPanel = panel
    panel.show(over: current?.window)
    Task { await readHeads() }
    nameSessions()
  }

  /// How many worktrees' HEADs are read at once.
  private static let headReads = 6

  /// Reads each worktree's HEAD, because an agent may have switched branches since its window loaded. Each shows
  /// as it arrives, so a slow repository does not hold up the rest.
  private func readHeads() async {
    let git = git
    var seen = Set<String>()
    var paths = recentWindows.map(\.model.repositoryPath).filter { seen.insert($0).inserted }[...]
    await withTaskGroup(of: (path: String, head: Repository.Head?).self) { group in
      for path in paths.prefix(Self.headReads) {
        group.addTask { (path, try? await Self.locateRepository(git, path).head) }
      }
      paths = paths.dropFirst(Self.headReads)
      for await result in group {
        if let head = result.head {
          for window in recentWindows where window.model.repositoryPath == result.path { window.model.headRead(head) }
        }
        if let path = paths.popFirst() {
          group.addTask { (path, try? await Self.locateRepository(git, path).head) }
        }
      }
    }
  }

  /// Lists the live sessions once for each configuration folder the windows' sessions run under, because a window
  /// an agent just opened has not listed them, so it knows its session only by id.
  private func nameSessions() {
    let reviews = recentWindows.compactMap(\.model.review).filter(\.needsSessionName)
    let client = agentSessions
    let byDirectories = Dictionary(grouping: reviews) { review -> [AgentKind: String] in
      guard let session = review.session, let directory = session.configDirectory else { return [:] }
      return [session.agent: directory]
    }
    for (directories, reviews) in byDirectories {
      Task {
        let listing = await Self.listSessions(client, directories)
        guard !listing.sessions.isEmpty else { return }
        for review in reviews { review.liveSessionsListed(listing.sessions) }
      }
    }
  }

  /// Runs `claude` and reads Codex's processes off the main actor, whatever the client does.
  @concurrent
  nonisolated private static func listSessions(
    _ client: AgentSessionsClient, _ configDirectories: [AgentKind: String]
  ) async -> AgentSessionsClient.Listing {
    await client.listAll(configDirectories: configDirectories)
  }

  /// Runs git off the main actor, whatever the client does.
  @concurrent
  nonisolated private static func locateRepository(_ git: GitClient, _ path: String) async throws -> Repository {
    try await git.locateRepository(path)
  }

  private func presentError(title: String, message: String) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    NSApp.activate()
    ActivityLog.shared.during("showing an alert", waitsForUser: true) { _ = alert.runModal() }
  }
}

/// One comparison's window: an AppKit window hosting SwiftUI content.
///
/// The app creates windows itself, so it can find the window for a comparison and focus it rather
/// than open a duplicate.
@MainActor
final class ComparisonWindow: NSObject, NSWindowDelegate {
  let model: ComparisonWindowModel
  let window: NSWindow
  private let closed: (ComparisonWindow) -> Void
  private let keyChanged: (ComparisonWindowModel, Bool) -> Void

  init(
    model: ComparisonWindowModel,
    closed: @escaping (ComparisonWindow) -> Void,
    keyChanged: @escaping (ComparisonWindowModel, Bool) -> Void
  ) {
    self.model = model
    self.closed = closed
    self.keyChanged = keyChanged
    let controller = NSHostingController(rootView: ComparisonWindowView(model: model))
    controller.sceneBridgingOptions = [.toolbars, .title]
    // The window sets its own size; SwiftUI's ideal sizes would otherwise shrink it.
    controller.sizingOptions = []
    // The style must be set before the content: SwiftUI bridges the toolbar, including the sidebar
    // toggle, when the controller is installed.
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.toolbarStyle = .automatic
    window.contentViewController = controller
    self.window = window
    super.init()
    window.tabbingMode = .automatic
    window.tabbingIdentifier = "Comparison"
    window.isReleasedWhenClosed = false
    // Comparison windows are not restored at launch; a relaunch starts from the CLI or the open panel.
    window.isRestorable = false
    window.setContentSize(NSSize(width: 1100, height: 720))
    window.contentMinSize = NSSize(width: 640, height: 400)
    window.delegate = self
  }

  func show(cascadingFrom previous: NSWindow?) {
    if let previous {
      window.setFrameTopLeftPoint(previous.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY)))
    } else {
      window.center()
    }
    window.makeKeyAndOrderFront(nil)
  }

  /// Comments typed and not saved go with the window, so closing it asks first.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if model.canCloseWithoutAsking { return true }
    Task {
      if await model.mayClose() { window.close() }
    }
    return false
  }

  func windowWillClose(_ notification: Notification) {
    closed(self)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    keyChanged(model, true)
  }

  func windowDidResignKey(_ notification: Notification) {
    keyChanged(model, false)
  }
}

/// The confirmation shown before opening a repository named by a link.
enum TrustAlert {
  static func run(path: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Open “\((path as NSString).lastPathComponent)”?"
    alert.informativeText = """
      A link asked Diffraction to open the repository at:
      \(path)

      Diffraction has not opened this repository before. Opening it runs git there, and git reads the \
      repository's own configuration. Only open repositories you trust.
      """
    let open = alert.addButton(withTitle: "Open")
    let cancel = alert.addButton(withTitle: "Cancel")
    // Return cancels, so a stray key press never opens an untrusted repository.
    open.keyEquivalent = ""
    cancel.keyEquivalent = "\r"
    NSApp.activate()
    let response = ActivityLog.shared.during("asking whether to trust a repository", waitsForUser: true) {
      alert.runModal()
    }
    return response == .alertFirstButtonReturn
  }
}

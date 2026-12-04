import AppKit
import DiffViewer
import OSLog
import ReviewUI
import SwiftUI

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "driver")

/// Drives the first window with real events, for screenshots and checks without UI scripting.
///
/// Pass `-DiffractionDrive "<steps>"` as launch arguments. The first window to open is driven, whether it
/// shows a sample (see ``SampleLaunch``) or a repository opened through the CLI. Steps are separated by
/// `;` and run in order once the window has loaded. Events go through `NSWindow.sendEvent(_:)`, so they
/// take the same path as typing and clicking: key bindings, the responder chain, and hit-testing.
///
/// | Step | Does |
/// |---|---|
/// | `type:jjk` | Types each character. |
/// | `key:down`, `key:shift-down`, `key:left`, `key:esc`, `key:return`, `key:cmd-return`, `key:opt-cmd-down`, `key:cmd-equal`, `key:cmd-minus` | Presses a key. |
/// | `post:cmd-equal` | Posts a key press to the app's event queue, so it arrives as typing does, through event monitors and the menu. Needs an active app. |
/// | `click:x,y` | Clicks at a point in the window's content, from its top left, in points. |
/// | `drag:x1,y1,x2,y2` | Drags between two points. |
/// | `scroll:dx,dy` | Scrolls by points, like a trackpad. |
/// | `menu:Title` | Chooses the menu item with that title. |
/// | `appearance:dark`, `appearance:light`, `appearance:dark-contrast`, `appearance:light-contrast` | Sets the app's appearance. |
/// | `size:1500,800` | Resizes the window's content. |
/// | `frame:3440,1410` | Sets the whole window's size, at the top left of the widest screen. |
/// | `wait:0.5` | Waits that many seconds. |
/// | `shot-popover:/path.png` | Captures the popover that shows, such as why a line cannot take a comment. |
/// | `shot:/path.png` | Captures the window with `screencapture`. |
/// | `snap:/path.png` | Renders the window's content in process, which works while the screen is locked. |
/// | `snap-frame:/path.png` | Renders the whole window, toolbar included, in process. |
/// | `snap-sheet:/path.png` | Renders the window's sheet, such as the session sheet, in process. |
/// | `views:/path.txt` | Writes the window's view tree with frames. |
/// | `toolbar:/path.txt` | Writes the toolbar's items in order, with where each is drawn, and the split view's panes. |
/// | `snap-inspector:/path.png` | Renders the inspector alone, in a window of its own. |
/// | `snap-settings:/path.png` | Renders Settings › General alone, in a window of its own. |
/// | `snap-sidebar:/path.png` | Renders the sidebar alone, in a window of its own, since the window's own sidebar does not render in process. |
/// | `next-commit`, `previous-commit` | Steps through a range's commits, as ⌃⌘] and ⌃⌘[ do. |
/// | `search:text`, `find-next`, `find-previous` | Searches the diff, as typing in the search field does, and steps through the matches. |
/// | `filter:text`, `filter-type:swift`, `viewed`, `tree:on`, `tree:off` | Filters the sidebar by name or type, marks the current file viewed, or switches the full-depth tree (which writes the preference). |
/// | `inspector`, `comment-review`, `send`, `send-again`, `approve`, `approve:quiet`, `primary` | Toggles the inspector, puts the keys in the note field, sends the review, sends the latest round's prompt again, approves it (without notifying, with `quiet`), or presses the toolbar's prominent button, without the menu, which needs a key window. |
/// | `reply:c1:text` | Replies in a thread as the user, as its reply field does. |
/// | `sessions` | Opens the session sheet, as the toolbar's session button does. |
/// | `state:/path.txt` | Writes what the sidebar's footer and the session button say about sending, and where the keys, the cursor, and the diff's scroll position are. |
/// | `text:/path.txt` | Writes each file's text and highlighting state, one line per file. |
/// | `since` | Shows the changes since the latest round, or the whole review again, as ⌥⌘R does. |
/// | `since-round:2`, `since-commit:HEAD~1`, `since-more` | Counts the changes since from a round or a commit, or opens or closes the sheet that takes a revision, as the banner's menu does. |
/// | `since-menu:/path.txt` | Writes the rounds and commits the banner's menu lists, with their checkmarks. |
/// | `unsaved:cancel:/path.png`, `unsaved:anyway:/path.png` | Answers the next warning about unsaved comments (issue #61) after rendering its sheet to the path, which may be left out. The warning shows as a real sheet. Put it before the step that sends. |
/// | `mark-reviewed`, `undo-mark-reviewed` | Marks the code reviewed, as Review › Mark as Reviewed does, or takes the checkpoint back. |
/// | `since-upstream` | Shows or leaves out the upstream changes in the changes since a round, as the banner's button does. |
/// | `image:path`, `image-mode:oneUp`, `image-side`, `image-split:0.3`, `image-fit`, `image-actual`, `image-close` | Opens an image file in the image diff, as a click on it does, picks a mode (`twoUp`, `oneUp`, `difference`, `split`), switches One-Up's side, puts Split's divider, fits or shows actual size, or goes back. |
/// | `since-again` | Compares again after a comparison took too long, as the banner's Try Again does. |
/// | `font:20`, `font:Menlo,20`, `font:reset` | Sets the diff's font size, and family, as Settings does (which writes the preference), or removes both. |
/// | `unified`, `side-by-side` | Switches the layout, as the toolbar does, without remembering it. |
/// | `whitespace`, `next-change` | Hides or shows whitespace changes, or goes to the next change, without the menu or toolbar. |
/// | `choose:1`, `choose:copy`, `choose:auto`, `choose:cancel` | Answers the session sheet: the session at that index, copying the prompt, choosing automatically, or Cancel. |
/// | `ax:/path.txt` | Writes the window's accessibility tree, as assistive apps would read it. |
/// | `run:command` | Runs a shell command and waits for it, such as an edit for live refresh to pick up. |
/// | `stall:3` | Blocks the main thread for that many seconds, to see the watchdog's fault in the log. |
/// | `close` | Closes the window, as its close button does. |
/// | `go-to-window` | Opens or closes Go to Window, as ⌘K does. While it shows, the steps that press keys, click, and capture act on its panel. |
/// | `open:/path`, `open:/path,main..feature` | Opens another window, on a repository's working tree or a revision. |
/// | `minimize` | Minimises the driven window, as its yellow button does. |
/// | `windows:/path.txt` | Writes the open windows, most recently used first, and which is key, minimised, in full screen, or in another Space. |
/// | `quit` | Quits. |
@MainActor
enum DevelopmentDriver {
  static let script: String? = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "-DiffractionDrive"), arguments.indices.contains(index + 1) else {
      return nil
    }
    return arguments[index + 1]
  }()

  static func run(in driven: NSWindow, model: ComparisonWindowModel, coordinator: WindowCoordinator) async {
    guard let script else { return }
    // Screenshots should show an active window, so a driven run takes focus once.
    NSApp.activate()
    driven.makeKeyAndOrderFront(nil)
    // Let the document load and the first frame draw.
    try? await Task.sleep(for: .seconds(1))
    for step in script.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !step.isEmpty {
      logger.info("Step: \(step, privacy: .public)")
      let window = coordinator.goToWindowPanel ?? driven
      let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
      let argument = parts.count > 1 ? parts[1] : ""
      switch parts[0] {
      case "type":
        for character in argument {
          let lower = String(character).lowercased()
          let flags: NSEvent.ModifierFlags = lower == String(character) ? [] : .shift
          key(String(character), code: letterCodes[lower] ?? 0, flags: flags, in: window)
        }
      case "key": press(argument, in: window)
      case "post": post(argument, in: window)
      case "click":
        let point = numbers(argument)
        click(at: CGPoint(x: point[0], y: point[1]), in: window)
      case "drag":
        let values = numbers(argument)
        drag(from: CGPoint(x: values[0], y: values[1]), to: CGPoint(x: values[2], y: values[3]), in: window)
      case "scroll":
        let values = numbers(argument)
        scroll(dx: values[0], dy: values[1], in: window)
      case "menu": chooseMenuItem(argument)
      case "appearance": setAppearance(argument)
      case "wait": try? await Task.sleep(for: .seconds(Double(argument) ?? 0.5))
      case "size":
        let size = numbers(argument)
        window.setContentSize(NSSize(width: size[0], height: size[1]))
      case "frame":
        // The whole window, at the top left of the widest screen, such as an ultrawide display.
        let size = numbers(argument)
        if let screen = NSScreen.screens.max(by: { $0.visibleFrame.width < $1.visibleFrame.width }) {
          let visible = screen.visibleFrame
          window.setFrame(
            NSRect(x: visible.minX, y: visible.maxY - size[1], width: size[0], height: size[1]), display: true)
        }
        logger.info("Window frame: \(NSStringFromRect(window.frame), privacy: .public)")
      case "shot": capture(window, to: argument)
      case "shot-popover":
        // A popover is a window of its own, so neither `shot` nor `snap` includes it.
        if let popover = NSApp.windows.first(where: { $0.isVisible && $0.className.contains("Popover") }) {
          capture(popover, to: argument)
        } else {
          logger.error("shot-popover: no popover")
        }
      case "snap": snapshot(window, to: argument)
      case "snap-frame": snapshot(window, to: argument, wholeFrame: true)
      case "snap-sheet":
        if let sheet = window.attachedSheet { snapshot(sheet, to: argument) } else { logger.error("snap-sheet: no sheet") }
      // Menu commands act on the key window, and a window cannot become key while the screen is locked.
      case "inspector": model.inspectorButtonTapped()
      case "views": writeViewTree(of: window, to: argument)
      case "toolbar": writeToolbar(of: window, to: argument)
      case "snap-inspector": await snapshotInspector(of: model, to: argument)
      case "snap-sidebar": await snapshotSidebar(of: model, to: argument)
      case "snap-settings": await snapshotSettings(to: argument)
      case "filter": model.activeSidebar.filterText = argument
      case "search": model.searchText = argument
      case "find-next": model.activeDiff?.nextMatch()
      case "next-commit": model.nextCommit()
      case "previous-commit": model.previousCommit()
      case "find-previous": model.activeDiff?.previousMatch()
      case "filter-type": model.activeSidebar.toggleType(argument)
      case "viewed": if let path = model.viewedTarget { model.viewedToggled(path) }
      case "tree": UserDefaults.standard.set(argument == "on", forKey: SidebarView.fullTreeKey)
      case "font": setFont(argument)
      case "comment-review": model.review?.commentOnReview()
      case "send": await model.sendToAgentTapped()
      case "send-again": await model.sendAgainTapped()
      case "approve": await model.approveTapped(notifies: argument != "quiet")
      case "primary": await model.primaryReviewActionTapped()
      case "reply": await reply(argument, in: model)
      case "sessions": await model.review?.chooseSessionTapped()
      case "choose": await answerSessionChoice(argument, in: model)
      case "state": writeSendState(of: model, to: argument)
      case "text":
        let lines = model.activeDiff?.textStateDescription ?? ["No diff"]
        try? lines.joined(separator: "\n").write(toFile: argument, atomically: true, encoding: .utf8)
      case "since": model.changesSinceToggled()
      case "since-round":
        if let round = model.review?.rounds.first(where: { String($0.number) == argument }) {
          model.changesSincePointChosen(.round(round))
        }
      case "since-commit":
        if let problem = await model.changesSinceRevisionEntered(argument) { logger.error("since-commit: \(problem)") }
      case "since-more": model.changesSince?.isEnteringRevision.toggle()
      case "since-menu": writeChangesSinceMenu(of: model, to: argument)
      case "since-again": model.changesSinceTryAgain()
      case "image": model.showImage(argument)
      case "image-mode": if let mode = ImageDiffModel.Mode(rawValue: argument) { model.imageDiff?.mode = mode }
      case "image-side": model.imageDiff?.toggleSide()
      case "image-split": if let fraction = Double(argument) { model.imageDiff?.splitFraction = fraction }
      case "image-fit": model.imageDiff?.fitTapped()
      case "image-actual": model.imageDiff?.actualSizeTapped()
      case "image-close": model.imageDiffClosed()
      case "since-upstream": model.changesSinceUpstreamToggled()
      case "mark-reviewed": await model.markAsReviewedTapped()
      case "undo-mark-reviewed": await model.undoMarkAsReviewedTapped()
      case "unsaved": answerUnsavedComments(argument, in: window, model: model)
      case "whitespace": await model.whitespaceToggled()
      case "unified": model.layoutChosen(.unified)
      case "side-by-side": model.layoutChosen(.sideBySide)
      case "next-change": model.activeDiff?.nextChange()
      case "ax": writeAccessibilityTree(of: window, to: argument)
      case "run": runShell(argument)
      case "stall": blockMainThread(seconds: Double(argument) ?? 3)
      case "close": driven.performClose(nil)
      case "go-to-window": coordinator.goToWindowMenuItemSelected()
      case "open":
        let parts = argument.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard !parts[0].isEmpty else {
          logger.error("open: no path")
          break
        }
        coordinator.openDevelopmentWindow(path: parts[0], comparison: parts.count > 1 ? .revision(parts[1]) : .workingTree)
      case "minimize": driven.miniaturize(nil)
      case "windows":
        let lines = coordinator.recentWindows.map { open in
          let window = open.window
          return "\(open.model.title) (\(open.model.comparison.title))"
            + (window.isKeyWindow ? " key" : "") + (NSApp.orderedWindows.first === window ? " front" : "") + (window.isMiniaturized ? " minimised" : "")
            + (window.styleMask.contains(.fullScreen) ? " full-screen" : "")
            + (window.isOnActiveSpace ? "" : " other-space")
        }
        try? lines.joined(separator: "\n").write(toFile: argument, atomically: true, encoding: .utf8)
      case "quit": NSApp.terminate(nil)
      default: logger.error("Unknown step \(step, privacy: .public)")
      }
      // Let layout, drawing, and any async work settle between steps.
      try? await Task.sleep(for: .milliseconds(150))
    }
  }

  /// Writes the diff's font as Settings does: `20`, `Menlo,20`, or `reset`.
  private static func setFont(_ argument: String) {
    let defaults = UserDefaults.standard
    guard argument != "reset" else {
      defaults.removeObject(forKey: DiffFont.familyKey)
      defaults.removeObject(forKey: DiffFont.sizeKey)
      return
    }
    let parts = argument.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    if parts.count > 1 { defaults.set(parts[0], forKey: DiffFont.familyKey) }
    if let size = parts.last.flatMap(Double.init) { defaults.set(size, forKey: DiffFont.sizeKey) }
  }

  /// Replies as the user in a thread, given as `c1:text`.
  private static func reply(_ argument: String, in model: ComparisonWindowModel) async {
    let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let thread = model.review?.threads.first(where: { $0.id.description == parts[0] }) else {
      logger.error("reply: no thread \(argument, privacy: .public)")
      return
    }
    thread.replyDraft = parts[1]
    await thread.replyTapped()
  }

  /// Where the pointer is over the driven window, in the same coordinates as `click:`.
  private static func mouseInWindow() -> String {
    guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && !$0.className.contains("Popover") }),
      let content = window.contentView
    else { return "no window" }
    let point = window.mouseLocationOutsideOfEventStream
    return "\(Int(point.x)),\(Int(content.bounds.height - point.y))"
  }

  /// Writes the footer's send line and the toolbar's session button, which `snap` cannot draw under glass.
  private static func writeSendState(of model: ComparisonWindowModel, to path: String) {
    guard let review = model.review else { return }
    let button = PrimaryReviewButton(review: review, canApprove: model.canApprove, action: {})
    var lines = [
      "Session button: \(review.targetDescription)",
      "Prominent button: \(button.isApprove ? "Approve" : "Send to Agent"), \(button.isEnabled ? "enabled, tinted" : "disabled, plain")\(button.isWaiting ? ", waiting for the agent" : "")",
      "Send Again: \(review.canSendAgain ? "enabled" : "disabled")",
      "Help: \(button.help)",
      "Agent status: \(review.agentStatus ?? "none")",
      "App active: \(NSApp.isActive), window key: \(NSApp.keyWindow != nil)",
      "Mouse in window, from the top left: \(mouseInWindow())",
      "Cursor: \(model.activeDiff?.cursor.map { "row \($0.row), \($0.side)" } ?? "none")",
      "Note: \(review.note.text.debugDescription)",
    ]
    for window in NSApp.windows where window.isVisible {
      guard let responder = window.firstResponder else { continue }
      lines.append("Keys: \(type(of: responder))")
      if let diff = (responder as? NSView)?.enclosingScrollView as? DiffScrollView {
        lines.append("Diff scrolled to: \(diff.contentView.bounds.minY), document height \(diff.documentView?.frame.height ?? 0)")
      }
    }
    for other in NSApp.windows where other.isVisible {
      lines.append("Window: \(other.className) \(Int(other.frame.minX)),\(Int(other.frame.minY)) \(Int(other.frame.width))x\(Int(other.frame.height)) level \(other.level.rawValue)")
    }
    switch review.lastSend {
    case let .pushed(round, session, approval, again)?:
      lines.append(
        "Footer: "
          + SidebarView.pushedText(
            round: round, session: session, state: review.deliveryState, agentWasBusy: review.lastRoundAgentWasBusy,
            approval: approval, again: again))
    case let .copied(round, prompt, reason, approval, again)?:
      lines.append(
        "Footer: "
          + SidebarView.copiedText(round: round, explanation: reason.explanation, approval: approval, again: again))
      lines.append("Prompt: \(prompt.replacingOccurrences(of: "\n", with: " / "))")
    case let .approvedQuietly(round)?: lines.append("Footer: Round \(round) approved. Your agent was not told.")
    case let .markedReviewed(round)?: lines.append("Footer: " + SidebarView.markedReviewedText(round: round))
    case let .checkpointUndone(round, removed)?:
      lines.append("Footer: " + SidebarView.checkpointUndoneText(round: round, removedReview: removed))
    case let .failed(message)?: lines.append("Footer: \(message)")
    case nil: lines.append("Footer: nothing sent")
    }
    lines.append("Delivery state: \(review.deliveryState.map { "\($0)" } ?? "none")")
    if let moved = review.lastBaseMove { lines.append("Base move: " + SidebarView.baseMoveText(moved)) }
    lines.append("Base: \(review.review?.base ?? "none")")
    for round in review.roundSummaries {
      lines.append(
        "Round \(round.number)\(round.approved ? " (approved)" : "")\(round.checkpoint ? " (checkpoint)" : ""): \(round.delivery); \(round.pickedUp ?? "not picked up"); \(round.commentCount) comments")
      lines += round.notes.map { "  \($0)" }
    }
    for thread in review.threads {
      lines.append("Thread \(thread.id): \(thread.anchorDescription), \(thread.anchor?.status.rawValue ?? "not placed")")
    }
    if let since = model.changesSince {
      lines.append("\(since.point.bannerTitle()): \(since.problem ?? (since.isLoading ? "loading" : "loaded"))")
      for file in since.diff?.document.files ?? [] { lines.append("  \(file.status.code) \(file.path)") }
      lines += since.notes.map { "  \($0)" }
    }
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
  }

  /// Answers the session sheet as its buttons do.
  private static func answerSessionChoice(_ answer: String, in model: ComparisonWindowModel) async {
    guard let review = model.review, let choice = review.sessionChoice else {
      logger.error("choose: no session sheet is open")
      return
    }
    switch answer {
    case "copy": await review.sessionChosen(nil)
    case "auto": await review.automaticSessionChosen()
    case "cancel": review.sessionChoiceCancelled()
    default:
      guard let index = Int(answer), choice.sessions.indices.contains(index) else {
        logger.error("choose: no session \(answer, privacy: .public)")
        return
      }
      await review.sessionChosen(choice.sessions[index])
    }
  }

  private static func numbers(_ text: String) -> [CGFloat] {
    text.split(separator: ",").map { CGFloat(Double($0.trimmingCharacters(in: .whitespaces)) ?? 0) }
  }

  // MARK: Keys

  /// US layout key codes, because the text input system reads the key code, not the characters.
  private static let letterCodes: [String: UInt16] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
    "m": 46, " ": 49,
  ]

  private static let keyCodes: [String: (code: UInt16, character: String)] = [
    "down": (125, String(UnicodeScalar(NSDownArrowFunctionKey)!)),
    "up": (126, String(UnicodeScalar(NSUpArrowFunctionKey)!)),
    "left": (123, String(UnicodeScalar(NSLeftArrowFunctionKey)!)),
    "right": (124, String(UnicodeScalar(NSRightArrowFunctionKey)!)),
    "esc": (53, "\u{1B}"),
    "return": (36, "\r"),
    "tab": (48, "\t"),
    "space": (49, " "),
    "c": (8, "c"),
    // For View › Bigger, Smaller, and Actual Size: `cmd-equal`, `cmd-shift-plus`, `cmd-minus`, `cmd-zero`.
    "equal": (24, "="),
    "plus": (24, "+"),
    "minus": (27, "-"),
    "zero": (29, "0"),
    // For the image diff's Fit, `cmd-nine`.
    "nine": (25, "9"),
  ]

  /// Posts a key press to the event queue, as the window server delivers typing.
  private static func post(_ name: String, in window: NSWindow) {
    let (character, code, flags) = parseKey(name)
    guard let character, let event = keyEvent(character, code: code, flags: flags, in: window) else { return }
    NSApp.postEvent(event, atStart: false)
  }

  private static func parseKey(_ name: String) -> (character: String?, code: UInt16, flags: NSEvent.ModifierFlags) {
    var flags: NSEvent.ModifierFlags = []
    var parts = name.split(separator: "-").map(String.init)
    let key = parts.removeLast()
    for modifier in parts {
      switch modifier {
      case "shift": flags.insert(.shift)
      case "cmd": flags.insert(.command)
      case "opt": flags.insert(.option)
      case "ctrl": flags.insert(.control)
      default: break
      }
    }
    if ["down", "up", "left", "right"].contains(key) { flags.formUnion([.numericPad, .function]) }
    return (keyCodes[key]?.character, keyCodes[key]?.code ?? 0, flags)
  }

  private static func press(_ name: String, in window: NSWindow) {
    var flags: NSEvent.ModifierFlags = []
    var parts = name.split(separator: "-").map(String.init)
    let key = parts.removeLast()
    for modifier in parts {
      switch modifier {
      case "shift": flags.insert(.shift)
      case "cmd": flags.insert(.command)
      case "opt": flags.insert(.option)
      case "ctrl": flags.insert(.control)
      default: break
      }
    }
    if ["down", "up", "left", "right"].contains(key) { flags.formUnion([.numericPad, .function]) }
    guard let entry = keyCodes[key] else { return }
    // Key equivalents go to the menu first, as they do when typed.
    if flags.contains(.command) || flags.contains(.control) {
      if let event = keyEvent(entry.character, code: entry.code, flags: flags, in: window),
        NSApp.mainMenu?.performKeyEquivalent(with: event) == true
      {
        return
      }
    }
    self.key(entry.character, code: entry.code, flags: flags, in: window)
  }

  private static func keyEvent(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags, in window: NSWindow)
    -> NSEvent?
  {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, characters: characters,
      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
  }

  private static func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [], in window: NSWindow) {
    guard let event = keyEvent(characters, code: code, flags: flags, in: window) else { return }
    // A window that is not key drops key events, so they go straight to the first responder then.
    if NSApp.isActive && window.isKeyWindow {
      window.sendEvent(event)
    } else {
      window.firstResponder?.keyDown(with: event)
    }
  }

  // MARK: Mouse

  private static func windowPoint(_ point: CGPoint, in window: NSWindow) -> CGPoint {
    let height = window.contentView?.bounds.height ?? 0
    return CGPoint(x: point.x, y: height - point.y)
  }

  private static func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow, clicks: Int = 1)
    -> NSEvent?
  {
    NSEvent.mouseEvent(
      with: type, location: windowPoint(point, in: window), modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
      clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1)
  }

  private static func click(at point: CGPoint, in window: NSWindow) {
    // The view tracks the drag by reading events from the queue, so the release is queued first.
    if let up = mouseEvent(.leftMouseUp, at: point, in: window) { NSApp.postEvent(up, atStart: false) }
    if let down = mouseEvent(.leftMouseDown, at: point, in: window) { send(down, in: window) }
  }

  private static func drag(from start: CGPoint, to end: CGPoint, in window: NSWindow) {
    let steps = 8
    for step in 1...steps {
      let t = CGFloat(step) / CGFloat(steps)
      let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
      if let event = mouseEvent(.leftMouseDragged, at: point, in: window) { NSApp.postEvent(event, atStart: false) }
    }
    if let up = mouseEvent(.leftMouseUp, at: end, in: window) { NSApp.postEvent(up, atStart: false) }
    if let down = mouseEvent(.leftMouseDown, at: start, in: window) { send(down, in: window) }
  }

  /// A window of an inactive app treats a mouse-down as the click that activates it, so then the event
  /// goes straight to the view under it.
  private static func send(_ event: NSEvent, in window: NSWindow) {
    if NSApp.isActive && window.isKeyWindow {
      window.sendEvent(event)
    } else if let view = window.contentView?.hitTest(event.locationInWindow) {
      view.mouseDown(with: event)
    }
  }

  private static func scroll(dx: CGFloat, dy: CGFloat, in window: NSWindow) {
    guard
      let cgEvent = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
    else { return }
    let frame = window.frame
    let screenHeight = window.screen?.frame.height ?? 0
    cgEvent.location = CGPoint(x: frame.midX + 150, y: screenHeight - frame.midY)
    guard let event = NSEvent(cgEvent: cgEvent) else { return }
    window.sendEvent(event)
  }

  // MARK: Menus and appearance

  private static func chooseMenuItem(_ title: String) {
    func find(_ menu: NSMenu) -> (NSMenu, Int)? {
      for (index, item) in menu.items.enumerated() {
        if item.title == title { return (menu, index) }
        if let submenu = item.submenu, let found = find(submenu) { return found }
      }
      return nil
    }
    guard let menu = NSApp.mainMenu, let (owner, index) = find(menu) else {
      logger.error("No menu item \(title, privacy: .public)")
      return
    }
    owner.update()
    owner.performActionForItem(at: index)
  }

  /// Writes the items of the menu that chooses what changes are counted from, with their checkmarks. The main
  /// menu's copy is empty while the app is inactive, so this makes its own.
  private static func writeChangesSinceMenu(of model: ComparisonWindowModel, to path: String) {
    let menu = NSHostingMenu(rootView: ChangesSinceMenuItems(model: model))
    menu.update()
    let lines = menu.items.map { item in
      item.isSeparatorItem ? "---" : "\(item.state == .on ? "✓" : " ") \(item.title)\(item.isEnabled ? "" : " (disabled)")"
    }
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
  }

  /// High-contrast appearances cannot be created by name, so the contrast variants force the diff's
  /// increased-contrast palette instead. The rest of the window keeps the standard appearance.
  private static func setAppearance(_ name: String) {
    NSApp.appearance = NSAppearance(named: name.hasPrefix("dark") ? .darkAqua : .aqua)
    DiffScrollView.increasedContrastOverride = name.hasSuffix("contrast") ? true : nil
  }

  /// Shows the next unsaved-comments warning as a real sheet, renders it, and answers it: `cancel` or `anyway`,
  /// then an optional path.
  private static func answerUnsavedComments(_ argument: String, in window: NSWindow, model: ComparisonWindowModel) {
    let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
    let proceeds = parts.first == "anyway"
    let path = parts.count > 1 ? parts[1] : nil
    model.confirmUnsavedComments = { prompt in
      let alert = prompt.makeAlert()
      async let response = alert.beginSheetModal(for: window)
      try? await Task.sleep(for: .milliseconds(500))
      logger.info("Unsaved comments: \(alert.messageText, privacy: .public) \(alert.informativeText, privacy: .public)")
      if let path, let sheet = window.attachedSheet { snapshot(sheet, to: path) }
      alert.buttons[proceeds ? 0 : 1].performClick(nil)
      let answer = UnsavedCommentsPrompt.proceeds(await response)
      // Later warnings show as the window shows them.
      model.confirmUnsavedComments = { prompt in await prompt.ask(on: window) }
      return answer
    }
  }

  /// Blocks the main thread, as a hang would, so the watchdog reports it.
  private static func blockMainThread(seconds: Double) {
    Thread.sleep(forTimeInterval: seconds)
  }

  private static func runShell(_ command: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      logger.error("Could not run \(command, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }
  }

  // MARK: Output

  private static func capture(_ window: NSWindow, to path: String) {
    window.displayIfNeeded()
    CATransaction.flush()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-o", "-x", "-l", String(window.windowNumber), path]
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      logger.error("screencapture failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Renders the window's inspector alone, in a window of its own, because the inspector slides in with an
  /// animation that does not run while the screen is locked.
  private static func snapshotInspector(of model: ComparisonWindowModel, to path: String) async {
    guard let review = model.review else { return }
    let view = NSHostingView(
      rootView: ReviewInspector(
        threads: review.threads, rounds: review.roundSummaries, problem: review.problem,
        agentStatus: review.agentStatus, sessionName: review.review == nil ? nil : review.targetDescription,
        threadTextScale: DiffFont.current.scale, note: review.note, noteRestriction: model.noteRestriction,
        select: { _ in }, commentOnReview: {}
      )
      .frame(width: 300, height: 700))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.orderFront(nil)
    try? await Task.sleep(for: .seconds(1))
    snapshot(window, to: path)
    window.orderOut(nil)
  }

  /// Renders Settings › General, where the diff's font is chosen.
  private static func snapshotSettings(to path: String) async {
    let view = NSHostingView(rootView: GeneralSettingsView().frame(width: 560, height: 420))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.orderFront(nil)
    try? await Task.sleep(for: .seconds(1))
    snapshot(window, to: path)
    window.orderOut(nil)
  }

  private static func snapshotSidebar(of model: ComparisonWindowModel, to path: String) async {
    let sidebar = model.activeSidebar
    let view = NSHostingView(
      rootView: NavigationStack {
        SidebarView(
          model: sidebar, content: model.content, liveUpdatesProblem: model.liveUpdatesProblem,
          reviewSummary: model.review?.summary, retryLiveUpdates: {},
          toggleViewed: { model.viewedToggled($0) },
          matchCounts: model.searchMatchCounts,
          commits: model.commits, selectedCommit: model.commitDiff?.commit.id,
          selection: .constant(model.selectedFilePath))
      }
      .frame(width: 280, height: 600))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 280, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSApp.appearance
    window.contentView = view
    window.orderFront(nil)
    try? await Task.sleep(for: .seconds(1))
    snapshot(window, to: path)
    window.orderOut(nil)
  }

  /// Writes the window's view tree, one view per line with its class and frame, to see what is on screen.
  /// The toolbar's items in order, with their kind and where each is drawn, and the inspector's left edge.
  private static func writeToolbar(of window: NSWindow, to path: String) {
    var lines: [String] = []
    for item in window.toolbar?.items ?? [] {
      let frame = item.view.map { $0.convert($0.bounds, to: nil) }
      let place = frame.map { "\(Int($0.minX))..\(Int($0.maxX))" } ?? "no view"
      lines.append("\(type(of: item)) \(item.itemIdentifier.rawValue) \(place)\(item.isBordered ? " bordered" : "")")
    }
    func splitItems(_ view: NSView) {
      if let split = view as? NSSplitView {
        lines.append("Split view panes: " + split.arrangedSubviews.map { pane in
          let frame = pane.convert(pane.bounds, to: nil)
          return "\(Int(frame.minX))..\(Int(frame.maxX))"
        }.joined(separator: ", "))
      }
      for subview in view.subviews { splitItems(subview) }
    }
    if let content = window.contentView { splitItems(content) }
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
  }

  private static func writeViewTree(of window: NSWindow, to path: String) {
    var lines: [String] = []
    func walk(_ view: NSView, depth: Int) {
      guard depth < 40 else { return }
      let frame = view.convert(view.bounds, to: nil)
      lines.append(String(repeating: "  ", count: depth) + "\(type(of: view)) \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))\(view.isHidden ? " hidden" : "")")
      for subview in view.subviews { walk(subview, depth: depth + 1) }
    }
    if let root = window.contentView?.superview ?? window.contentView { walk(root, depth: 0) }
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
  }

  /// Renders the window's layers in process and writes a PNG. Unlike `shot`, this works while the screen
  /// is locked, but it does not draw the window's frame or effects such as Liquid Glass.
  private static func snapshot(_ window: NSWindow, to path: String, wholeFrame: Bool = false) {
    window.displayIfNeeded()
    CATransaction.flush()
    let content = wholeFrame ? window.contentView?.superview : window.contentView
    guard let view = content, let layer = view.layer else { return }
    let scale = window.backingScaleFactor
    let size = view.bounds.size
    guard size.width > 0, size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return }
    context.setFillColor(NSColor.windowBackgroundColor.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
    context.scaleBy(x: scale, y: scale)
    if layer.isGeometryFlipped || view.isFlipped {
      context.translateBy(x: 0, y: size.height)
      context.scaleBy(x: 1, y: -1)
    }
    layer.render(in: context)
    guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
  }

  /// Walks the accessibility tree from the window, depth first, through the same methods the
  /// accessibility server calls, and writes one line per element.
  private static func writeAccessibilityTree(of window: NSWindow, to path: String) {
    var lines: [String] = []
    func describe(_ element: Any, depth: Int) {
      guard depth < 40, let node = AccessibilityNode(element) else { return }
      if node.isElement || depth < 2 {
        let focused = node.isFocused ? " [focused]" : ""
        lines.append(
          String(repeating: "  ", count: depth) + "\(node.role) label=\"\(node.label)\" value=\"\(node.value)\"\(focused)")
      }
      for child in node.children { describe(child, depth: depth + 1) }
    }
    lines.append("First responder: \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "none")")
    describe(window, depth: 0)
    // SwiftUI's own elements are not views, so the walk above stops at the hosting view. The diff is
    // walked from its scroll view too.
    if let diff = window.contentView?.firstDescendant(of: DiffScrollView.self)?.documentView {
      lines.append("Diff subtree:")
      describe(diff, depth: 1)
    }
    if let focused = window.firstResponder?.accessibilityFocusedUIElement, let node = AccessibilityNode(focused) {
      let frame = (focused as? NSAccessibilityElement)?.accessibilityFrame() ?? .zero
      lines.append("Focused element: \(node.role) \(node.value) at y=\(Int(frame.minY))")
    }
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
  }
}

/// What the accessibility tree dump reads from windows, views, and elements.
@MainActor
private struct AccessibilityNode {
  var role: String
  var label: String
  var value: String
  var isFocused: Bool
  var isElement: Bool
  var children: [Any]

  init?(_ element: Any) {
    if let view = element as? NSView {
      self.init(
        role: view.accessibilityRole(), label: view.accessibilityLabel(), value: view.accessibilityValue(),
        isFocused: view.isAccessibilityFocused(), isElement: view.isAccessibilityElement(),
        children: view.accessibilityChildren())
    } else if let element = element as? NSAccessibilityElement {
      self.init(
        role: element.accessibilityRole(), label: element.accessibilityLabel(), value: element.accessibilityValue(),
        isFocused: element.isAccessibilityFocused(), isElement: element.isAccessibilityElement(),
        children: element.accessibilityChildren())
    } else if let window = element as? NSWindow {
      self.init(
        role: window.accessibilityRole(), label: window.accessibilityLabel(), value: window.accessibilityValue(),
        isFocused: window.isAccessibilityFocused(), isElement: window.isAccessibilityElement(),
        children: window.accessibilityChildren())
    } else {
      return nil
    }
  }

  private init(
    role: NSAccessibility.Role?, label: String?, value: Any?, isFocused: Bool, isElement: Bool, children: [Any]?
  ) {
    self.role = role?.rawValue ?? "?"
    self.label = label ?? ""
    self.value = value.map { "\($0)" } ?? ""
    self.isFocused = isFocused
    self.isElement = isElement
    self.children = children ?? []
  }
}

extension NSView {
  func firstDescendant<View: NSView>(of type: View.Type) -> View? {
    for subview in subviews {
      if let match = subview as? View ?? subview.firstDescendant(of: type) { return match }
    }
    return nil
  }
}

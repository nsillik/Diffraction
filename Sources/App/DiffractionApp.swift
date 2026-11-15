import AppKit
import Dependencies
import Git
import OSLog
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
    }
  }

  var body: some Scene {
    Settings {
      SettingsView()
    }
    .commands {
      DiffractionCommands(coordinator: appDelegate.coordinator)
    }
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let coordinator = WindowCoordinator()

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = true
    let event = NSAppleEventManager.shared().currentAppleEvent
    logger.info("Will finish launching; event \(event.map { "\($0.eventClass) \($0.eventID)" } ?? "none", privacy: .public)")
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Warm the tool lookup, which reads PATH from the login shell once.
    Task {
      @Dependency(\.tools) var tools
      _ = await tools.environment()
    }
    // A URL arrives after this method, so the launch notification tells a bare launch apart.
    // It is false when Launch Services started the app to open a URL.
    let isBareLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
    logger.info("Finished launching; bare launch: \(isBareLaunch)")
    @Dependency(\.context) var context
    if isBareLaunch && coordinator.windows.isEmpty && context != .test {
      coordinator.openRepositoryMenuItemSelected()
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    logger.info("Received \(urls.count) URL(s)")
    Task {
      for url in urls {
        await coordinator.urlOpened(url)
      }
    }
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

  var body: some Commands {
    CommandGroup(after: .appSettings) {
      Button("Install Command Line Tool…") {
        Task { await coordinator.installCommandLineToolMenuItemSelected() }
      }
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
    }
    SidebarCommands()
  }
}

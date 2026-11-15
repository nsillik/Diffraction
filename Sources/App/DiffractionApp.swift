import AppKit
import Dependencies
import Git
import SwiftUI

@main
struct DiffractionApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  init() {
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
  private var receivedURLAtLaunch = false
  private var isLaunching = true

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    isLaunching = false
    // Warm the tool lookup, which reads PATH from the login shell once.
    Task {
      @Dependency(\.tools) var tools
      _ = await tools.environment()
    }
    // A bare launch offers to open a repository. A launch from a URL opens that URL's window instead.
    guard !receivedURLAtLaunch else { return }
    DispatchQueue.main.async { [coordinator] in
      if coordinator.windows.isEmpty { coordinator.openRepositoryMenuItemSelected() }
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    if isLaunching { receivedURLAtLaunch = true }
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

import Dependencies
import Foundation
import Git
import Observation

/// The user's tool path overrides, stored in user defaults.
nonisolated enum ToolOverrides {
  static func key(_ tool: Tool) -> String { "ToolOverride.\(tool.rawValue)" }

  static func current() -> [Tool: String] {
    var overrides: [Tool: String] = [:]
    for tool in Tool.allCases {
      if let path = UserDefaults.standard.string(forKey: key(tool)), !path.isEmpty { overrides[tool] = path }
    }
    return overrides
  }
}

@MainActor
@Observable
final class SettingsModel {
  /// Whether Send pushes to agent versions outside each agent's tested range, rather than copying the prompt. It
  /// covers Claude Code and Codex. The key is from when it covered Claude Code only, and kept so the choice stays.
  nonisolated static let allowsUntestedAgentVersionsKey = "AllowsUntestedClaudeCodeVersions"

  private(set) var environment: ToolEnvironment?
  var overrides: [Tool: String] = ToolOverrides.current()
  private(set) var commandLineToolStatus: CommandLineToolInstaller.Status = .notInstalled
  private(set) var installMessage: String?

  @ObservationIgnored @Dependency(\.tools) var tools
  @ObservationIgnored let installer = CommandLineToolInstaller.standard

  func task() async {
    commandLineToolStatus = installer.status
    environment = await tools.environment()
  }

  func overrideChanged(_ tool: Tool, to path: String) {
    overrides[tool] = path
    UserDefaults.standard.set(path, forKey: ToolOverrides.key(tool))
  }

  func lookUpAgainButtonTapped() async {
    environment = await tools.refresh()
  }

  func installCommandLineToolButtonTapped() async {
    do {
      try installer.install()
      commandLineToolStatus = installer.status
      let environment = await tools.environment()
      self.environment = environment
      if environment.searchPath.contains(installer.installDirectory.path) {
        installMessage = "Installed. Run diffraction in a new terminal window."
      } else {
        installMessage =
          "Installed, but \(installer.installDirectory.path) is not on your PATH. Add this line to your shell profile:\n\(installer.pathExportLine)"
      }
    } catch {
      commandLineToolStatus = installer.status
      installMessage = error.errorDescription
    }
  }
}

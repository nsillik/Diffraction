import Foundation

/// `diffraction setup claude`: registers the MCP server with Claude Code and adds the allow-list entries,
/// so nobody edits settings by hand (see docs/agentic-features.md, "Agent interface").
///
/// It works out what would change first, and changes nothing that is already right, so running it twice is
/// harmless. The server is registered through `claude mcp add`, which owns `~/.claude.json`. The allow-list
/// is in `~/.claude/settings.json`, which people edit too, so it is merged, never replaced, and the file as
/// it was is kept beside it the first time.
public struct ClaudeSetup: Sendable {
  /// Whose Claude Code configuration: the home folder. Tests and development pass a temporary one.
  public var home: URL
  /// What the registered server runs: this `diffraction`, preferring the stable link in `~/.local/bin`.
  public var command: String
  /// Runs `claude` with arguments and returns its status and output.
  public var runClaude: @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)

  public static let serverName = "diffraction"

  /// What the allow-list needs: the four MCP tools, and the CLI commands an agent uses.
  public static let allowEntries = [
    "mcp__diffraction__show_review",
    "mcp__diffraction__show_thread",
    "mcp__diffraction__reply",
    "mcp__diffraction__mark_addressed",
    "Bash(diffraction review:*)",
    "Bash(diffraction thread:*)",
    "Bash(diffraction reply:*)",
    "Bash(diffraction addressed:*)",
  ]

  public init(
    home: URL, command: String,
    runClaude: @escaping @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)
  ) {
    self.home = home
    self.command = command
    self.runClaude = runClaude
  }

  public var configURL: URL { home.appendingPathComponent(".claude.json") }
  public var settingsURL: URL { home.appendingPathComponent(".claude/settings.json") }
  public var backupURL: URL { home.appendingPathComponent(".claude/settings.json.before-diffraction") }

  /// What setup would change.
  public struct Plan: Equatable, Sendable {
    public enum Server: Equatable, Sendable {
      case add
      /// Registered with another command, such as an older copy of the app.
      case update(from: String)
    }

    public var server: Server?
    public var missingEntries: [String]

    public var isEmpty: Bool { server == nil && missingEntries.isEmpty }
  }

  public func plan() throws(SetupError) -> Plan {
    let config = try readObject(configURL)
    var server: Plan.Server? = .add
    if let existing = (config["mcpServers"] as? [String: Any])?[Self.serverName] as? [String: Any] {
      let existingCommand = existing["command"] as? String ?? ""
      let existingArguments = existing["args"] as? [String] ?? []
      if existingCommand == command, existingArguments == ["mcp"] {
        server = nil
      } else {
        server = .update(from: ([existingCommand] + existingArguments).joined(separator: " "))
      }
    }
    let settings = try readObject(settingsURL)
    let allowed = Set(((settings["permissions"] as? [String: Any])?["allow"] as? [String]) ?? [])
    return Plan(server: server, missingEntries: Self.allowEntries.filter { !allowed.contains($0) })
  }

  /// The plan in words, one change per line.
  public func describe(_ plan: Plan) -> String {
    guard !plan.isEmpty else {
      return "Claude Code is already set up for Diffraction. Nothing to change."
    }
    var lines = ["Setting up Claude Code for Diffraction will:"]
    switch plan.server {
    case .add?:
      lines.append("- Register the MCP server \"\(Self.serverName)\" for all your projects, running: \(command) mcp")
      lines.append("  (claude mcp add --scope user, which writes \(configURL.path))")
    case let .update(from)?:
      lines.append("- Change the MCP server \"\(Self.serverName)\" from running: \(from)")
      lines.append("  to running: \(command) mcp")
      lines.append("  (claude mcp remove and add, --scope user, which writes \(configURL.path))")
    case nil:
      break
    }
    if !plan.missingEntries.isEmpty {
      lines.append("- Allow these in \(settingsURL.path), so Claude Code does not ask each time:")
      lines += plan.missingEntries.map { "    \($0)" }
    }
    return lines.joined(separator: "\n")
  }

  /// Makes the changes in the plan. Restart running Claude Code sessions afterwards.
  public func apply(_ plan: Plan) async throws(SetupError) {
    if let server = plan.server {
      if case .update = server {
        try await claude(["mcp", "remove", "--scope", "user", Self.serverName])
      }
      try await claude(["mcp", "add", "--scope", "user", Self.serverName, "--", command, "mcp"])
    }
    guard !plan.missingEntries.isEmpty else { return }
    var settings = try readObject(settingsURL)
    var permissions = settings["permissions"] as? [String: Any] ?? [:]
    var allow = permissions["allow"] as? [String] ?? []
    allow += plan.missingEntries.filter { !allow.contains($0) }
    permissions["allow"] = allow
    settings["permissions"] = permissions
    try writeSettings(settings)
  }

  // MARK: Files

  private func claude(_ arguments: [String]) async throws(SetupError) {
    let result: (status: Int32, output: String)
    do {
      result = try await runClaude(arguments)
    } catch {
      throw .claudeFailed(arguments.joined(separator: " "), error.localizedDescription)
    }
    guard result.status == 0 else { throw .claudeFailed(arguments.joined(separator: " "), result.output) }
  }

  /// A JSON object from a file, or an empty one if the file is missing.
  private func readObject(_ url: URL) throws(SetupError) -> [String: Any] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    do {
      let data = try Data(contentsOf: url)
      if data.isEmpty { return [:] }
      guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw SetupError.notAnObject(url.path)
      }
      return object
    } catch let error as SetupError {
      throw error
    } catch {
      throw .unreadable(url.path, error.localizedDescription)
    }
  }

  /// Writes the settings through a temporary file and a rename, keeping the original once as a backup.
  private func writeSettings(_ settings: [String: Any]) throws(SetupError) {
    let manager = FileManager.default
    do {
      try manager.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      if manager.fileExists(atPath: settingsURL.path), !manager.fileExists(atPath: backupURL.path) {
        try manager.copyItem(at: settingsURL, to: backupURL)
      }
      var data = try JSONSerialization.data(
        withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
      data.append(0x0A)
      try data.write(to: settingsURL, options: .atomic)
    } catch {
      throw .unwritable(settingsURL.path, error.localizedDescription)
    }
  }
}

public enum SetupError: Error, Equatable, Sendable, LocalizedError {
  case unreadable(String, String)
  case notAnObject(String)
  case unwritable(String, String)
  case claudeFailed(String, String)
  case claudeNotFound

  public var errorDescription: String? {
    switch self {
    case let .unreadable(path, message): "Could not read \(path): \(message)"
    case let .notAnObject(path): "\(path) is not a JSON object, so Diffraction leaves it alone. Fix it, then try again."
    case let .unwritable(path, message): "Could not write \(path): \(message)"
    case let .claudeFailed(command, output):
      "claude \(command) failed\(output.isEmpty ? "." : ": \(output.trimmingCharacters(in: .whitespacesAndNewlines))")"
    case .claudeNotFound:
      "Claude Code's claude command was not found on your PATH. Install Claude Code, then run this again."
    }
  }
}

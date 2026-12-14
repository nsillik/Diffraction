import Darwin
import Foundation

/// `diffraction setup claude`: registers the MCP server with Claude Code and adds the allow-list entries,
/// so nobody edits settings by hand (see docs/agentic-features.md, "Setting up Claude Code").
///
/// It works out what would change first, and changes nothing that is already right, so running it twice is
/// harmless. The server is registered through `claude mcp add`, which owns `.claude.json`. The allow-list is
/// in `settings.json`, which people edit and often keep in a dotfiles repository, so the entries are inserted
/// into the file's own text, through any link, keeping its mode, and a copy of the file as it was is kept
/// beside it each time it changes.
public struct ClaudeSetup: Sendable {
  /// Where Claude Code keeps its configuration: `.claude.json` and `settings.json`.
  public struct Locations: Sendable, Equatable {
    public var config: URL
    public var settings: URL

    /// As Claude Code finds them: in `CLAUDE_CONFIG_DIR` when it is set, and otherwise `~/.claude.json` and
    /// `~/.claude/settings.json`.
    public init(home: URL, configDirectory: String?) {
      if let directory = configDirectory, !directory.isEmpty {
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        config = folder.appendingPathComponent(".claude.json")
        settings = folder.appendingPathComponent("settings.json")
      } else {
        config = home.appendingPathComponent(".claude.json")
        settings = home.appendingPathComponent(".claude/settings.json")
      }
    }
  }

  public var locations: Locations
  /// What the registered server runs: this `diffraction`, preferring the stable link in `~/.local/bin`.
  public var command: String
  /// Runs `claude` with arguments, in the same environment, and returns its status and output.
  public var runClaude: @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)

  public static let serverName = "diffraction"

  /// What the allow-list needs: the MCP tools, and the CLI commands an agent uses.
  public static let allowEntries = [
    "mcp__diffraction__show_review",
    "mcp__diffraction__show_thread",
    "mcp__diffraction__create_comment",
    "mcp__diffraction__reply",
    "mcp__diffraction__mark_addressed",
    "Bash(diffraction review:*)",
    "Bash(diffraction thread:*)",
    "Bash(diffraction comment:*)",
    "Bash(diffraction reply:*)",
    "Bash(diffraction addressed:*)",
  ]

  public init(
    locations: Locations, command: String,
    runClaude: @escaping @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)
  ) {
    self.locations = locations
    self.command = command
    self.runClaude = runClaude
  }

  public var configURL: URL { locations.config }
  public var settingsURL: URL { locations.settings }
  public var backupURL: URL { settingsURL.appendingPathExtension("before-diffraction") }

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
    let allowed = try allowList(in: try readObject(settingsURL))
    return Plan(server: server, missingEntries: Self.allowEntries.filter { !allowed.contains($0) })
  }

  /// The string entries already allowed. A `permissions` that is not an object, or an `allow` that is not
  /// an array, is refused rather than guessed at.
  private func allowList(in settings: [String: Any]) throws(SetupError) -> Set<String> {
    guard let permissions = settings["permissions"] else { return [] }
    guard let object = permissions as? [String: Any] else {
      throw .unexpectedShape(settingsURL.path, "permissions is not an object")
    }
    guard let allow = object["allow"] else { return [] }
    guard let array = allow as? [Any] else { throw .unexpectedShape(settingsURL.path, "permissions.allow is not a list") }
    return Set(array.compactMap { $0 as? String })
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
      let target = Self.resolved(settingsURL)
      let place = target == settingsURL ? settingsURL.path : "\(settingsURL.path), which links to \(target.path)"
      lines.append("- Allow these in \(place), so Claude Code does not ask each time:")
      lines += plan.missingEntries.map { "    \($0)" }
      lines.append("  (the file as it was is kept as \(backupURL.lastPathComponent))")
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
    try addAllowEntries(plan.missingEntries)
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

  /// A JSON object from a file, through any link, or an empty one if the file is missing.
  private func readObject(_ url: URL) throws(SetupError) -> [String: Any] {
    let target = Self.resolved(url)
    guard FileManager.default.fileExists(atPath: target.path) else { return [:] }
    do {
      let data = try Data(contentsOf: target)
      if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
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

  /// Inserts the entries into the settings file's own text, so every other byte stays as the user wrote it.
  ///
  /// A link, as from a dotfiles repository, is followed: the file it points to changes, keeps its mode, and
  /// stays a regular file. A copy of the file as it was is written first.
  private func addAllowEntries(_ entries: [String]) throws(SetupError) {
    let target = Self.resolved(settingsURL)
    let manager = FileManager.default
    let original: String?
    var mode: mode_t = 0o600
    if manager.fileExists(atPath: target.path) {
      do {
        let data = try Data(contentsOf: target)
        original = String(decoding: data, as: UTF8.self)
        var info = stat()
        if stat(target.path, &info) == 0 { mode = info.st_mode & 0o777 }
        try Self.write(data, to: backupURL, mode: mode)
      } catch let error as SetupError {
        throw error
      } catch {
        throw .unreadable(target.path, error.localizedDescription)
      }
    } else {
      original = nil
    }
    let updated = try SettingsText.addingAllowEntries(entries, to: original ?? "", path: settingsURL.path)
    do {
      try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch {
      throw .unwritable(target.path, error.localizedDescription)
    }
    try Self.write(Data(updated.utf8), to: target, mode: mode)
  }

  /// The file a path names, with links followed. A path that does not exist yet is returned as it is.
  static func resolved(_ url: URL) -> URL {
    guard let real = realpath(url.path, nil) else { return url }
    defer { free(real) }
    return URL(fileURLWithPath: String(cString: real))
  }

  /// Writes through a temporary file in the same folder and a rename, so the file is never half written,
  /// and gives it `mode`.
  static func write(_ data: Data, to url: URL, mode: mode_t) throws(SetupError) {
    let folder = url.deletingLastPathComponent().path
    var template = Array((folder + "/.diffraction-XXXXXX").utf8CString)
    let fd = mkstemp(&template)
    guard fd >= 0 else { throw .unwritable(url.path, String(cString: strerror(errno))) }
    let temporary = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    var succeeded = false
    defer {
      close(fd)
      if !succeeded { unlink(temporary) }
    }
    let written = data.withUnsafeBytes { buffer -> Bool in
      var offset = 0
      while offset < buffer.count {
        let result = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if result < 0 {
          if errno == EINTR { continue }
          return false
        }
        offset += result
      }
      return true
    }
    guard written, fchmod(fd, mode) == 0, fsync(fd) == 0, rename(temporary, url.path) == 0 else {
      throw .unwritable(url.path, String(cString: strerror(errno)))
    }
    succeeded = true
  }
}

public enum SetupError: Error, Equatable, Sendable, LocalizedError {
  case unreadable(String, String)
  case notAnObject(String)
  case unexpectedShape(String, String)
  case unwritable(String, String)
  case claudeFailed(String, String)
  case claudeNotFound
  case codexFailed(String, String)
  case codexNotFound
  /// A command printed something setup does not understand, so it changes nothing.
  case unexpectedOutput(String, String)

  public var errorDescription: String? {
    switch self {
    case let .unreadable(path, message): "Could not read \(path): \(message)"
    case let .notAnObject(path): "\(path) is not a JSON object, so Diffraction leaves it alone. Fix it, then try again."
    case let .unexpectedShape(path, problem):
      "In \(path), \(problem), so Diffraction leaves the file alone. Fix it, then try again."
    case let .unwritable(path, message): "Could not write \(path): \(message)"
    case let .claudeFailed(command, output):
      "claude \(command) failed\(output.isEmpty ? "." : ": \(output.trimmingCharacters(in: .whitespacesAndNewlines))")"
    case .claudeNotFound:
      "Claude Code's claude command was not found on your PATH. Install Claude Code, then run this again."
    case let .codexFailed(command, output):
      "codex \(command) failed\(output.isEmpty ? "." : ": \(output.trimmingCharacters(in: .whitespacesAndNewlines))")"
    case .codexNotFound:
      "Codex's codex command was not found on your PATH. Install Codex, then run this again."
    case let .unexpectedOutput(command, output):
      "\(command) printed something Diffraction does not understand, so nothing was changed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
  }
}

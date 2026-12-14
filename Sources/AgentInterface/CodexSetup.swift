import Darwin
import Foundation

/// `diffraction setup codex`: registers the MCP server with Codex, and lets Codex run the review commands
/// outside its sandbox, so nobody edits Codex's configuration by hand (see docs/agentic-features.md, "Setting
/// up Codex").
///
/// It works out what would change first, and changes nothing that is already right, so running it twice is
/// harmless. The server is registered through `codex mcp add`, which owns `config.toml`. Codex runs shell
/// commands in a sandbox that cannot write the review store, so a rules file of Diffraction's own,
/// `$CODEX_HOME/rules/diffraction.rules`, allows the review commands to run outside it, as Claude Code's
/// allow-list does. No file the user wrote is edited.
public struct CodexSetup: Sendable {
  /// Codex's home folder: `CODEX_HOME` when it is set, otherwise `~/.codex`.
  public var home: URL
  /// What the registered server runs: this `diffraction`, preferring the stable link in `~/.local/bin`.
  public var command: String
  /// Runs `codex` with arguments, in the same environment, and returns its status and output.
  public var runCodex: @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)

  public static let serverName = "diffraction"

  /// The review commands an agent runs, which write the review store outside the workspace. Opening a window
  /// with `diffraction` alone is left out, so Codex asks first, as Claude Code does.
  public static let allowedCommands = ["review", "thread", "reply", "addressed", "comment"]

  /// The rules file's whole text. Codex reads every `.rules` file in its `rules` folder.
  public static let rules = """
    # Written by `diffraction setup codex`. Running it again rewrites this file.
    # Diffraction's review commands write its review store, in ~/Library/Application Support/Diffraction,
    # which Codex's sandbox cannot write, so they run outside it without asking.
    prefix_rule(
        pattern = ["diffraction", [\(allowedCommands.map { "\"\($0)\"" }.joined(separator: ", "))]],
        decision = "allow",
        justification = "Diffraction's review commands write its review store, outside the workspace.",
    )

    """

  public init(
    home: URL, command: String,
    runCodex: @escaping @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)
  ) {
    self.home = home
    self.command = command
    self.runCodex = runCodex
  }

  /// Codex's home folder, as Codex finds it.
  public static func home(environment: [String: String], home: URL) -> URL {
    if let directory = environment["CODEX_HOME"], !directory.isEmpty {
      return URL(fileURLWithPath: directory, isDirectory: true)
    }
    return home.appendingPathComponent(".codex", isDirectory: true)
  }

  public var rulesURL: URL { home.appendingPathComponent("rules/diffraction.rules") }

  /// What setup would change.
  public struct Plan: Equatable, Sendable {
    public enum Server: Equatable, Sendable {
      case add
      /// Registered with another command, such as an older copy of the app.
      case update(from: String)
    }

    public enum Rules: Equatable, Sendable {
      case create
      /// The file is there with other text, such as an older version's.
      case replace
    }

    public var server: Server?
    public var rules: Rules?

    public var isEmpty: Bool { server == nil && rules == nil }
  }

  public func plan() async throws(SetupError) -> Plan {
    Plan(server: try await serverPlan(), rules: try rulesPlan())
  }

  /// Whether the server needs registering, from `codex mcp get diffraction --json`.
  private func serverPlan() async throws(SetupError) -> Plan.Server? {
    let arguments = ["mcp", "get", Self.serverName, "--json"]
    let result: (status: Int32, output: String)
    do {
      result = try await runCodex(arguments)
    } catch {
      throw .codexFailed(arguments.joined(separator: " "), error.localizedDescription)
    }
    guard result.status == 0 else {
      // Codex says so when the server is not registered. Anything else is a failure to report.
      if result.output.contains("No MCP server named") { return .add }
      throw .codexFailed(arguments.joined(separator: " "), result.output)
    }
    let registered = try Self.registeredCommand(result.output)
    return registered == [command, "mcp"] ? nil : .update(from: registered.joined(separator: " "))
  }

  /// The command a registration runs, with its arguments, from `codex mcp get --json`. A server reached by
  /// URL gives its URL.
  static func registeredCommand(_ output: String) throws(SetupError) -> [String] {
    // Codex may print notices before the JSON object.
    guard let start = output.firstIndex(of: "{"),
      let object = (try? JSONSerialization.jsonObject(with: Data(output[start...].utf8))) as? [String: Any],
      let transport = object["transport"] as? [String: Any]
    else { throw .unexpectedOutput("codex mcp get \(serverName) --json", output) }
    if let url = transport["url"] as? String { return [url] }
    return [transport["command"] as? String ?? ""] + (transport["args"] as? [String] ?? [])
  }

  private func rulesPlan() throws(SetupError) -> Plan.Rules? {
    guard FileManager.default.fileExists(atPath: rulesURL.path) else { return .create }
    do {
      return try String(contentsOf: ClaudeSetup.resolved(rulesURL), encoding: .utf8) == Self.rules ? nil : .replace
    } catch {
      throw .unreadable(rulesURL.path, error.localizedDescription)
    }
  }

  /// The plan in words, one change per line.
  public func describe(_ plan: Plan) -> String {
    guard !plan.isEmpty else {
      return "Codex is already set up for Diffraction. Nothing to change."
    }
    var lines = ["Setting up Codex for Diffraction will:"]
    switch plan.server {
    case .add?:
      lines.append("- Register the MCP server \"\(Self.serverName)\" for all your projects, running: \(command) mcp")
      lines.append("  (codex mcp add, which writes \(home.appendingPathComponent("config.toml").path))")
    case let .update(from)?:
      lines.append("- Change the MCP server \"\(Self.serverName)\" from running: \(from)")
      lines.append("  to running: \(command) mcp")
      lines.append("  (codex mcp add, which writes \(home.appendingPathComponent("config.toml").path))")
    case nil:
      break
    }
    if let rules = plan.rules {
      let commands = Self.allowedCommands.map { "diffraction \($0)" }.joined(separator: ", ")
      lines.append(
        "- \(rules == .create ? "Write" : "Rewrite") \(rulesURL.path), so Codex runs \(commands) outside its sandbox without asking")
    }
    return lines.joined(separator: "\n")
  }

  /// Makes the changes in the plan. Restart running Codex sessions afterwards.
  public func apply(_ plan: Plan) async throws(SetupError) {
    if plan.server != nil {
      // `codex mcp add` replaces a registration of the same name.
      let arguments = ["mcp", "add", Self.serverName, "--", command, "mcp"]
      let result: (status: Int32, output: String)
      do {
        result = try await runCodex(arguments)
      } catch {
        throw .codexFailed(arguments.joined(separator: " "), error.localizedDescription)
      }
      guard result.status == 0 else { throw .codexFailed(arguments.joined(separator: " "), result.output) }
    }
    if plan.rules != nil {
      let folder = rulesURL.deletingLastPathComponent()
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      } catch {
        throw .unwritable(folder.path, error.localizedDescription)
      }
      // A link, as from a dotfiles repository, is followed, so it stays a link.
      try ClaudeSetup.write(Data(Self.rules.utf8), to: ClaudeSetup.resolved(rulesURL), mode: 0o644)
    }
  }
}

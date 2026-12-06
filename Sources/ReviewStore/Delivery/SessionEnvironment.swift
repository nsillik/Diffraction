import Foundation

/// The agent session a command runs in, as the agent tells its shell commands and MCP servers.
///
/// Claude Code exports `CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_MESSAGING_SOCKET` to the commands it runs,
/// and a session started with `CLAUDE_CONFIG_DIR` keeps its registry and agent list there. Codex exports
/// `CODEX_THREAD_ID` to its shell commands, and keeps its sessions in `CODEX_HOME`. The CLI passes these to the
/// app only inside a handoff token file, so a `diffraction://` link from elsewhere can never choose where a
/// review is pushed (see docs/agentic-features.md, "Choosing the session").
public struct SessionEnvironment: Codable, Hashable, Sendable {
  /// The agent the session runs.
  public var agent: AgentKind
  /// The session's UUID: `CLAUDE_CODE_SESSION_ID`, or Codex's `CODEX_THREAD_ID`.
  public var id: String
  /// Claude Code's inbox socket, from `CLAUDE_CODE_MESSAGING_SOCKET`. Codex has none.
  public var socketPath: String?
  /// The agent's configuration folder when it is not the default: `CLAUDE_CONFIG_DIR`, or `CODEX_HOME`.
  public var configDirectory: String?

  public init(agent: AgentKind = .claudeCode, id: String, socketPath: String? = nil, configDirectory: String? = nil) {
    self.agent = agent
    self.id = id
    self.socketPath = socketPath
    self.configDirectory = configDirectory
  }

  /// The session a process runs in, or nil outside an agent. Values that could not be real are dropped.
  ///
  /// A process can see both agents' variables, such as a Codex session started from a Claude Code session's
  /// shell. Then `innermost` says which agent is the nearer ancestor; it walks the process tree unless a test
  /// replaces it, and Claude Code wins when it cannot tell.
  public init?(
    environment: [String: String], innermost: () -> AgentKind? = { SessionEnvironment.innermostAgent(of: getpid()) }
  ) {
    let claude = Self.claudeCode(environment)
    let codex = Self.codex(environment)
    switch (claude, codex) {
    case let (claude?, codex?): self = innermost() == .codex ? codex : claude
    case let (claude?, nil): self = claude
    case let (nil, codex?): self = codex
    case (nil, nil): return nil
    }
  }

  private static func claudeCode(_ environment: [String: String]) -> SessionEnvironment? {
    guard let id = environment["CLAUDE_CODE_SESSION_ID"], isPlausibleID(id) else { return nil }
    return SessionEnvironment(
      agent: .claudeCode, id: id,
      socketPath: environment["CLAUDE_CODE_MESSAGING_SOCKET"].flatMap { isPlausibleSocketPath($0) ? $0 : nil },
      configDirectory: environment["CLAUDE_CONFIG_DIR"].flatMap { isPlausiblePath($0) ? $0 : nil })
  }

  private static func codex(_ environment: [String: String]) -> SessionEnvironment? {
    guard let id = environment["CODEX_THREAD_ID"], isPlausibleID(id) else { return nil }
    return SessionEnvironment(
      agent: .codex, id: id, configDirectory: environment["CODEX_HOME"].flatMap { isPlausiblePath($0) ? $0 : nil })
  }

  /// The agent whose process is the nearest ancestor of `pid`, or nil if neither is found with confidence.
  public static func innermostAgent(of pid: Int32) -> AgentKind? {
    let found = Processes.nearestAncestor(of: pid) { process -> Ancestor? in
      ancestor(name: Processes.name(process), executable: Processes.executable(process)) {
        Processes.arguments(process)
      }
    }
    guard case let .agent(agent)? = found else { return nil }
    return agent
  }

  /// What an ancestor process says about the agent a command runs in.
  enum Ancestor: Equatable {
    case agent(AgentKind)
    /// A `node` process that runs something else, which may be an agent this does not recognize. It stops the
    /// walk, so an outer agent is not taken for the inner one.
    case unknownNode
  }

  /// What a process is, from its name, its executable, and, only when needed, its arguments; nil for a process
  /// that is no agent, such as a shell.
  ///
  /// Codex's process is named `codex`. Claude Code's executable is named after its version, such as
  /// `~/.local/share/claude/versions/2.1.334`, or `claude`. Installed with npm, Claude Code runs as `node` with
  /// its `cli.js` from `@anthropic-ai/claude-code`, or a `claude` link to it, as its script.
  static func ancestor(name: String?, executable: String?, arguments: () -> [String]) -> Ancestor? {
    if name == "codex" { return .agent(.codex) }
    if let executable, isClaudeCode(executable) { return .agent(.claudeCode) }
    guard name == "node" || executable.map({ ($0 as NSString).lastPathComponent == "node" }) == true else { return nil }
    // The script is the first argument after node's own options.
    let script = arguments().dropFirst().first { !$0.hasPrefix("-") }
    return script.map(isClaudeCode) == true ? .agent(.claudeCode) : .unknownNode
  }

  private static func isClaudeCode(_ path: String) -> Bool {
    (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/")
      || path.contains("/@anthropic-ai/claude-code/")
  }

  /// The session with every value that could not be real dropped, or nil if its id could not be real. A
  /// session read back from a file goes through this, as one read from the environment does.
  public var validated: SessionEnvironment? {
    guard Self.isPlausibleID(id) else { return nil }
    return SessionEnvironment(
      agent: agent, id: id,
      socketPath: agent == .claudeCode ? socketPath.flatMap { Self.isPlausibleSocketPath($0) ? $0 : nil } : nil,
      configDirectory: configDirectory.flatMap { Self.isPlausiblePath($0) ? $0 : nil })
  }

  private enum CodingKeys: String, CodingKey {
    case agent, id, socketPath, configDirectory
  }

  /// A session written before Diffraction knew Codex has no agent, and is Claude Code's.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent) ?? .claudeCode
    id = try container.decode(String.self, forKey: .id)
    socketPath = try container.decodeIfPresent(String.self, forKey: .socketPath)
    configDirectory = try container.decodeIfPresent(String.self, forKey: .configDirectory)
  }

  /// A session id is a short run of letters, digits, and dashes, such as a UUID.
  public static func isPlausibleID(_ id: String) -> Bool {
    (1...128).contains(id.utf8.count)
      && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0)) }
  }

  /// An absolute path with no control characters.
  public static func isPlausiblePath(_ path: String) -> Bool {
    path.hasPrefix("/") && path.utf8.count < 4096
      && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }

  /// A Unix socket path must fit `sockaddr_un`, which holds 104 bytes with the terminator on macOS.
  static func isPlausibleSocketPath(_ path: String) -> Bool {
    isPlausiblePath(path) && path.utf8.count < 104
  }
}

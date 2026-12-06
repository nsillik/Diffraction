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

  /// The agent whose process is the nearest ancestor of `pid`, or nil if neither is found.
  ///
  /// Codex's process is named `codex`. Claude Code's executable is named after its version, such as
  /// `~/.local/share/claude/versions/2.1.334`, or `claude`.
  public static func innermostAgent(of pid: Int32) -> AgentKind? {
    Processes.nearestAncestor(of: pid) { ancestor -> AgentKind? in
      if Processes.name(ancestor) == "codex" { return .codex }
      guard let path = Processes.executable(ancestor) else { return nil }
      return (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/") ? .claudeCode : nil
    }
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

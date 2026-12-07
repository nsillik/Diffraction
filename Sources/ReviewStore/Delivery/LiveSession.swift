import Foundation

/// A running agent session: a Claude Code session, as `claude agents --json` and Claude Code's session registry
/// describe it, or a Codex CLI session, as its process and session file describe it (see
/// docs/agentic-features.md, "Choosing the session").
public struct LiveSession: Hashable, Sendable, Identifiable {
  /// The agent the session runs.
  public var agent: AgentKind
  /// The session's UUID: Claude Code's session id, or Codex's thread id.
  public var id: String
  /// The session's process. For Codex, the process that holds the session file open.
  public var pid: Int32
  /// The session's working directory.
  public var cwd: String
  /// The session's display name, if it has one.
  public var name: String?
  /// `busy`, `waiting`, or `idle`, from Claude Code or from Codex's background server. A Codex session in its own
  /// process does not say, so it is nil for one.
  public var status: String?
  /// What a waiting session waits for, such as `permission prompt`.
  public var waitingFor: String?
  public var startedAt: Date?
  /// Claude Code's inbox socket, from its registry. Codex has none.
  public var socketPath: String?
  /// The agent version the session runs: from Claude Code's registry, or from Codex's session file.
  public var version: AgentVersion?
  /// The session's last activity: when Claude Code's registry entry last changed status, or when Codex last
  /// wrote the session file.
  public var updatedAt: Date?
  /// The agent's configuration folder the session runs under, when it is not the default. For Codex, the
  /// `CODEX_HOME` that holds its session file.
  public var configDirectory: String?

  public init(
    agent: AgentKind = .claudeCode, id: String, pid: Int32, cwd: String, name: String? = nil, status: String? = nil,
    waitingFor: String? = nil, startedAt: Date? = nil, socketPath: String? = nil, version: AgentVersion? = nil,
    updatedAt: Date? = nil, configDirectory: String? = nil
  ) {
    self.agent = agent
    self.id = id
    self.pid = pid
    self.cwd = cwd
    self.name = name
    self.status = status
    self.waitingFor = waitingFor
    self.startedAt = startedAt
    self.socketPath = socketPath
    self.version = version
    self.updatedAt = updatedAt
    self.configDirectory = configDirectory
  }

  /// Whether the session waits for the user to answer a permission prompt. Only Claude Code says so.
  public var isWaitingOnPermission: Bool {
    status == "waiting" && waitingFor == "permission prompt"
  }
}

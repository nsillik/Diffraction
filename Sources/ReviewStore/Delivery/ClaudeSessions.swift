import Foundation

/// A running Claude Code session, as `claude agents --json` and Claude Code's session registry describe it.
public struct ClaudeSession: Hashable, Sendable, Identifiable {
  /// The session's UUID.
  public var id: String
  public var pid: Int32
  /// The session's working directory.
  public var cwd: String
  /// The session's display name, if it has one.
  public var name: String?
  /// `busy`, `waiting`, or `idle`.
  public var status: String?
  /// What a waiting session waits for, such as `permission prompt`.
  public var waitingFor: String?
  public var startedAt: Date?
  /// From the registry: the session's inbox socket.
  public var socketPath: String?
  /// From the registry: the Claude Code version the session runs.
  public var version: ClaudeVersion?
  /// From the registry: when the session last changed status, as a sign of its last activity.
  public var updatedAt: Date?

  public init(
    id: String, pid: Int32, cwd: String, name: String? = nil, status: String? = nil, waitingFor: String? = nil,
    startedAt: Date? = nil, socketPath: String? = nil, version: ClaudeVersion? = nil, updatedAt: Date? = nil
  ) {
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
  }

  /// Whether the session waits for the user to answer a permission prompt.
  public var isWaitingOnPermission: Bool {
    status == "waiting" && waitingFor == "permission prompt"
  }
}

/// Reads Claude Code's description of its sessions (see docs/agentic-features.md, "Live push").
///
/// Neither format is a formal public contract, so parsing is lenient: an entry that lacks what a push needs
/// is skipped, and unknown fields are ignored.
public enum ClaudeSessions {
  /// Parses `claude agents --json`: live sessions, each with an id, a process, and a working directory.
  /// Entries without a process, such as finished background sessions, are skipped.
  public static func parseAgents(_ data: Data) throws -> [ClaudeSession] {
    guard let entries = try JSONSerialization.jsonObject(with: data) as? [Any] else {
      throw ClaudeSessionsError.unexpectedOutput
    }
    return entries.compactMap { entry -> ClaudeSession? in
      guard let entry = entry as? [String: Any], let id = entry["sessionId"] as? String,
        SessionEnvironment.isPlausibleID(id), let pid = int32(entry["pid"]), pid > 0,
        let cwd = entry["cwd"] as? String, cwd.hasPrefix("/")
      else { return nil }
      return ClaudeSession(
        id: id, pid: pid, cwd: cwd, name: entry["name"] as? String, status: entry["status"] as? String,
        waitingFor: entry["waitingFor"] as? String, startedAt: date(entry["startedAt"]))
    }
  }

  /// What a session's registry file, `<config>/sessions/<pid>.json`, adds: its socket, version, and last
  /// activity. The file is used only if it names the same session, since process ids are reused.
  public static func addRegistry(_ data: Data, to session: inout ClaudeSession) {
    guard let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      entry["sessionId"] as? String == session.id, int32(entry["pid"]) == session.pid
    else { return }
    if let socket = entry["messagingSocketPath"] as? String, SessionEnvironment.isPlausibleSocketPath(socket) {
      session.socketPath = socket
    }
    session.version = (entry["version"] as? String).flatMap(ClaudeVersion.init)
    session.updatedAt = date(entry["updatedAt"])
  }

  /// Claude Code's configuration folder: `CLAUDE_CONFIG_DIR` if set, otherwise `~/.claude`.
  public static func configDirectory(_ override: String?, home: String) -> String {
    if let override, !override.isEmpty { return override }
    return (home as NSString).appendingPathComponent(".claude")
  }

  /// The registry file for a process.
  public static func registryPath(pid: Int32, configDirectory: String) -> String {
    (configDirectory as NSString).appendingPathComponent("sessions/\(pid).json")
  }

  private static func int32(_ value: Any?) -> Int32? {
    guard let number = value as? NSNumber else { return nil }
    let integer = number.int64Value
    return integer > 0 && integer <= Int64(Int32.max) ? Int32(integer) : nil
  }

  private static func date(_ value: Any?) -> Date? {
    guard let number = value as? NSNumber else { return nil }
    return Date(timeIntervalSince1970: number.doubleValue / 1000)
  }
}

public enum ClaudeSessionsError: Error, Equatable, Sendable, LocalizedError {
  case unexpectedOutput

  public var errorDescription: String? {
    switch self {
    case .unexpectedOutput: "Claude Code listed its sessions in a form Diffraction does not know."
    }
  }
}

/// A Claude Code version, such as 2.1.326.
public struct ClaudeVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
  public var components: [Int]

  public init(_ components: [Int]) {
    self.components = components
  }

  /// Parses `2.1.326` or `2.1.326 (Claude Code)`.
  public init?(_ text: String) {
    let word = text.split(separator: " ").first.map(String.init) ?? ""
    let parts = word.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
    guard parts.count >= 2, parts.count <= 4, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
    components = parts.map { $0! }
  }

  public var description: String { components.map(String.init).joined(separator: ".") }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    let count = max(lhs.components.count, rhs.components.count)
    for index in 0..<count {
      let left = index < lhs.components.count ? lhs.components[index] : 0
      let right = index < rhs.components.count ? rhs.components[index] : 0
      if left != right { return left < right }
    }
    return false
  }

  /// The versions live push has been run against (see docs/agentic-features.md, "Live push"). The inbox
  /// message format is not a public contract, so other versions get the prompt copied instead.
  public static let tested = ClaudeVersion([2, 1, 325])...ClaudeVersion([2, 1, 326])
}

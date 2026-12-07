import Foundation

/// Reads Claude Code's description of its sessions (see docs/agentic-features.md, "Live push").
///
/// Neither format is a formal public contract, so parsing is lenient: an entry that lacks what a push needs
/// is skipped, and unknown fields are ignored.
public enum ClaudeSessions {
  /// Parses `claude agents --json`: live sessions, each with an id, a process, and a working directory.
  /// Entries without a process, such as finished background sessions, are skipped.
  public static func parseAgents(_ data: Data) throws -> [LiveSession] {
    guard let entries = try JSONSerialization.jsonObject(with: data) as? [Any] else {
      throw ClaudeSessionsError.unexpectedOutput
    }
    return entries.compactMap { entry -> LiveSession? in
      guard let entry = entry as? [String: Any], let id = entry["sessionId"] as? String,
        SessionEnvironment.isPlausibleID(id), let pid = int32(entry["pid"]), pid > 0,
        let cwd = entry["cwd"] as? String, cwd.hasPrefix("/")
      else { return nil }
      return LiveSession(
        agent: .claudeCode, id: id, pid: pid, cwd: cwd, name: entry["name"] as? String, status: entry["status"] as? String,
        waitingFor: entry["waitingFor"] as? String, startedAt: date(entry["startedAt"]))
    }
  }

  /// What a session's registry file, `<config>/sessions/<pid>.json`, adds: its socket, version, and last
  /// activity. The file is used only if it names the same session, since process ids are reused.
  public static func addRegistry(_ data: Data, to session: inout LiveSession) {
    guard let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      entry["sessionId"] as? String == session.id, int32(entry["pid"]) == session.pid
    else { return }
    if let socket = entry["messagingSocketPath"] as? String, SessionEnvironment.isPlausibleSocketPath(socket) {
      session.socketPath = socket
    }
    session.version = (entry["version"] as? String).flatMap(AgentVersion.init)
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

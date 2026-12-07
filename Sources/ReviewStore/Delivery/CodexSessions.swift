import Foundation

/// Finds Codex CLI sessions (see docs/agentic-features.md, "Codex sessions").
///
/// Codex has no list of its live CLI sessions. Each one runs in a `codex` process that holds its session file
/// open, `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`, whose first line describes the
/// session. Names are in `$CODEX_HOME/session_index.jsonl`. None of these is a public contract, so parsing is
/// lenient: a file that lacks what a push needs is skipped, and unknown fields are ignored.
///
/// Only sessions whose `source` is `cli` are offered. Subagents, `codex exec`, and threads hosted by the
/// shared background server or the desktop app have other sources.
public enum CodexSessions {
  /// What a session file's first line, `{"type":"session_meta","payload":{…}}`, says about the session.
  public struct Meta: Equatable, Sendable {
    /// The thread id.
    public var id: String
    public var cwd: String
    /// `cli` for an interactive CLI session, or another source, or nil if it is not a plain string.
    public var source: String?
    public var version: AgentVersion?
    public var startedAt: Date?

    public init(id: String, cwd: String, source: String?, version: AgentVersion? = nil, startedAt: Date? = nil) {
      self.id = id
      self.cwd = cwd
      self.source = source
      self.version = version
      self.startedAt = startedAt
    }

    /// Whether the session is an interactive CLI session, the only kind Diffraction offers.
    public var isCLI: Bool { source == "cli" }
  }

  /// Codex's home folder: `CODEX_HOME` if set, otherwise `~/.codex`.
  public static func home(_ override: String?, home: String) -> String {
    if let override, !override.isEmpty { return override }
    return (home as NSString).appendingPathComponent(".codex")
  }

  /// The `CODEX_HOME` a session file lives in, if the path is a session file:
  /// `<home>/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`.
  public static func home(ofSessionFile path: String) -> String? {
    let components = path.split(separator: "/", omittingEmptySubsequences: false)
    guard components.count >= 7, let name = components.last, name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"),
      components[components.count - 5] == "sessions",
      components[(components.count - 4)...].dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
    else { return nil }
    let home = components.dropLast(5).joined(separator: "/")
    return home.isEmpty ? nil : home
  }

  /// The `CODEX_HOME` of a thread whose session file is among `files`, a process's open files: the file named
  /// `rollout-<time>-<thread id>.jsonl` under a home's `sessions` folder, where the time is
  /// `YYYY-MM-DDTHH-MM-SS`.
  public static func home(ofThread id: String, in files: [String]) -> String? {
    let suffix = "-\(id).jsonl"
    let timed = "rollout-".count + "2026-12-06T16-30-06".count
    return files.lazy.filter { path in
      let name = (path as NSString).lastPathComponent
      return name.hasSuffix(suffix) && name.count - suffix.count == timed
    }
    .compactMap(home(ofSessionFile:)).first
  }

  /// Parses a session file's first line. A line that is not session metadata, or lacks an id or an absolute
  /// directory, gives nil.
  public static func parseMeta(_ line: Data) -> Meta? {
    guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
      object["type"] as? String == "session_meta", let payload = object["payload"] as? [String: Any],
      let id = payload["id"] as? String, SessionEnvironment.isPlausibleID(id),
      let cwd = payload["cwd"] as? String, SessionEnvironment.isPlausiblePath(cwd)
    else { return nil }
    return Meta(
      id: id, cwd: cwd, source: payload["source"] as? String,
      version: (payload["cli_version"] as? String).flatMap(AgentVersion.init),
      startedAt: (payload["timestamp"] as? String).flatMap(date))
  }

  /// The names in `session_index.jsonl`, by thread id. The index is appended to, so the last line for an id
  /// wins, and a line that does not parse is skipped.
  public static func parseIndex(_ data: Data) -> [String: String] {
    var names: [String: String] = [:]
    for line in data.split(separator: 0x0A) {
      guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
        let id = entry["id"] as? String, let name = entry["thread_name"] as? String
      else { continue }
      names[id] = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return names
  }

  /// The CLI sessions whose files a process holds open. `files` are the process's open files; each session
  /// file's first line is read with `readFirstLine`, and its last activity with `modified`. A session under
  /// another home than `defaultHome` records it as its configuration folder, so a push uses the same one.
  public static func sessions(
    pid: Int32, files: [String], defaultHome: String, names: (String) -> [String: String] = { _ in [:] },
    readFirstLine: (String) -> Data? = CodexSessions.readFirstLine, modified: (String) -> Date? = CodexSessions.modified
  ) -> [LiveSession] {
    var seen = Set<String>()
    return files.compactMap { path -> LiveSession? in
      guard let home = home(ofSessionFile: path), let line = readFirstLine(path), let meta = parseMeta(line),
        meta.isCLI, seen.insert(meta.id).inserted
      else { return nil }
      return LiveSession(
        agent: .codex, id: meta.id, pid: pid, cwd: meta.cwd,
        name: names(home)[meta.id].flatMap { $0.isEmpty ? nil : $0 }, startedAt: meta.startedAt,
        version: meta.version, updatedAt: modified(path), configDirectory: home == defaultHome ? nil : home)
    }
  }

  /// Live CLI sessions: every `codex` process of this user that holds a CLI session file open. Working
  /// directories have symlinks resolved. Sessions under any `CODEX_HOME` are found; `defaultHome` is the one that
  /// needs no mention.
  public static func live(defaultHome: String) -> [LiveSession] {
    let defaultHome = canonical(defaultHome)
    var indexes: [String: [String: String]] = [:]
    let names = { (home: String) -> [String: String] in
      if let index = indexes[home] { return index }
      let index = FileManager.default.contents(atPath: (home as NSString).appendingPathComponent("session_index.jsonl"))
        .map(parseIndex) ?? [:]
      indexes[home] = index
      return index
    }
    var sessions: [LiveSession] = []
    for pid in Processes.all() where Processes.name(pid) == "codex" {
      for var session in Self.sessions(pid: pid, files: Processes.openFiles(pid), defaultHome: defaultHome, names: names)
      where !sessions.contains(where: { $0.id == session.id }) {
        session.cwd = canonical(session.cwd)
        sessions.append(session)
      }
    }
    return sessions
  }

  /// The one CLI session a `codex` process holds open, such as the session that started an MCP server, or nil
  /// if it holds none or several.
  public static func session(heldBy pid: Int32, defaultHome: String) -> LiveSession? {
    guard Processes.name(pid) == "codex" else { return nil }
    let held = sessions(pid: pid, files: Processes.openFiles(pid), defaultHome: canonical(defaultHome))
    return held.count == 1 ? held[0] : nil
  }

  /// The first line of a file, read up to 4 MB. The first line holds the session's instructions, so it can be
  /// long.
  public static func readFirstLine(_ path: String) -> Data? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    var line = Data()
    while line.count < 4 << 20 {
      guard let chunk = try? handle.read(upToCount: 64 << 10), !chunk.isEmpty else { break }
      if let end = chunk.firstIndex(of: 0x0A) {
        line.append(chunk[chunk.startIndex..<end])
        return line
      }
      line.append(chunk)
    }
    return line.isEmpty ? nil : line
  }

  /// When a file last changed.
  public static func modified(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
  }

  public static func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func date(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
  }
}

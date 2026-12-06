import Dependencies
import Foundation
import Git
import IssueReporting

/// Finds running agent sessions and pushes prompts into them, through Dependencies so tests never reach a real
/// session (see docs/agentic-features.md, "Live push").
public struct AgentSessionsClient: Sendable {
  /// One agent's live sessions, with working directories that have symlinks resolved. `configDirectory` is the
  /// agent's configuration folder the sessions run under, if not the default: `CLAUDE_CONFIG_DIR`, or
  /// `CODEX_HOME`. An agent that is not installed has no sessions.
  public var list: @Sendable (_ agent: AgentKind, _ configDirectory: String?) async throws -> [LiveSession]
  /// The version of the installed agent, used when a session does not say which it runs.
  public var installedVersion: @Sendable (_ agent: AgentKind) async -> AgentVersion?
  /// Delivers a prompt the agent's way: into Claude Code's inbox socket, or onto Codex's queue.
  public var push: @Sendable (_ text: String, _ route: PushRoute) async throws -> Void

  public init(
    list: @escaping @Sendable (_ agent: AgentKind, _ configDirectory: String?) async throws -> [LiveSession],
    installedVersion: @escaping @Sendable (_ agent: AgentKind) async -> AgentVersion?,
    push: @escaping @Sendable (_ text: String, _ route: PushRoute) async throws -> Void
  ) {
    self.list = list
    self.installedVersion = installedVersion
    self.push = push
  }

  /// Every agent's live sessions, and why any agent's could not be listed.
  public struct Listing: Equatable, Sendable {
    public var sessions: [LiveSession]
    /// Each agent whose sessions could not be listed, with why.
    public var failures: [AgentKind: String]

    public init(sessions: [LiveSession] = [], failures: [AgentKind: String] = [:]) {
      self.sessions = sessions
      self.failures = failures
    }

    /// The failures in words, one agent after another, or nil if every agent was listed.
    public var problem: String? {
      guard !failures.isEmpty else { return nil }
      return AgentKind.allCases.compactMap { agent in
        failures[agent].map { "\(agent.displayName)'s sessions could not be listed. \($0)" }
      }
      .joined(separator: " ")
    }
  }

  /// Lists every agent's sessions at once. One agent failing never hides another's sessions.
  /// `configDirectories` holds an agent's configuration folder when it is not the default.
  @concurrent public func listAll(configDirectories: [AgentKind: String] = [:]) async -> Listing {
    let list = list
    return await withTaskGroup(of: (AgentKind, Result<[LiveSession], any Error>).self) { group in
      for agent in AgentKind.allCases {
        group.addTask {
          do {
            return (agent, .success(try await list(agent, configDirectories[agent])))
          } catch {
            return (agent, .failure(error))
          }
        }
      }
      var results: [AgentKind: Result<[LiveSession], any Error>] = [:]
      for await (agent, result) in group { results[agent] = result }
      var listing = Listing()
      // In a fixed order, so the same sessions always list the same way.
      for agent in AgentKind.allCases {
        switch results[agent] {
        case let .success(sessions)?: listing.sessions += sessions
        case let .failure(error)?: listing.failures[agent] = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        case nil: break
        }
      }
      return listing
    }
  }
}

/// How a prompt reaches a session.
public enum PushRoute: Hashable, Sendable {
  /// Claude Code: one JSON line written into the session's inbox socket, if the process listening on it is
  /// `pid`, the session's own.
  case inbox(socketPath: String, pid: Int32)
  /// Codex: `codex queue --thread <thread> --message <text>`, which the running session picks up as the
  /// user's next message. `codexHome` is the session's `CODEX_HOME`, if not the default.
  case codexQueue(thread: String, codexHome: String?)
}

extension AgentSessionsClient: DependencyKey {
  public static var liveValue: AgentSessionsClient {
    AgentSessionsClient(
      list: { agent, configDirectory in
        switch agent {
        case .claudeCode: try await listClaudeCode(configDirectory: configDirectory)
        case .codex:
          // Reading processes and waiting on the background server block, so they get their own thread.
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[LiveSession], any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
              continuation.resume(with: Result { try listCodex(configDirectory: configDirectory) })
            }
          }
        }
      },
      installedVersion: { agent in
        @Dependency(\.tools) var tools
        let tool: Tool = agent == .claudeCode ? .claude : .codex
        let found = await tools.environment()
        guard let executable = try? found.require(tool) else { return nil }
        let environment =
          agent == .claudeCode
          ? claudeEnvironment(configDirectory: nil, path: found.pathVariable)
          : codexEnvironment(codexHome: nil, path: found.pathVariable)
        guard let output = try? await Subprocess.run(
            executable: executable.path, arguments: ["--version"], environment: environment, timeout: .seconds(10)),
          output.status == 0
        else { return nil }
        return AgentVersion(String(decoding: output.standardOutput, as: UTF8.self))
      },
      push: { text, route in
        switch route {
        case let .inbox(path, pid):
          // The write can block for its timeout on a session that stops reading, so it gets its own thread.
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
              continuation.resume(with: Result { () throws(InboxError) in try InboxSocket.push(text, to: path, listenerPID: pid) })
            }
          }
        case let .codexQueue(thread, codexHome):
          @Dependency(\.tools) var tools
          let found = await tools.environment()
          let codex = try found.require(.codex)
          let output = try await Subprocess.run(
            executable: codex.path, arguments: ["queue", "--thread", thread, "--message", text],
            environment: codexEnvironment(codexHome: codexHome, path: found.pathVariable), timeout: .seconds(20))
          guard output.status == 0 else {
            throw AgentSessionsError.queueFailed(
              output.standardErrorText.isEmpty ? "status \(output.status)" : output.standardErrorText)
          }
        }
      }
    )
  }

  /// Fails loudly, so a test that forgets to replace it never lists or messages a real session.
  public static var testValue: AgentSessionsClient {
    AgentSessionsClient(
      list: { agent, _ in
        reportIssue("AgentSessionsClient.list is not set in this test.")
        throw AgentSessionsError.listFailed(agent, "Not available in tests.")
      },
      installedVersion: { _ in
        reportIssue("AgentSessionsClient.installedVersion is not set in this test.")
        return nil
      },
      push: { _, _ in
        reportIssue("AgentSessionsClient.push is not set in this test.")
        throw AgentSessionsError.queueFailed("Not available in tests.")
      }
    )
  }

  /// Claude Code's sessions from `claude agents --json`, each with what its registry entry adds. Without
  /// `claude` there are none.
  private static func listClaudeCode(configDirectory: String?) async throws -> [LiveSession] {
    @Dependency(\.tools) var tools
    let found = await tools.environment()
    guard let claude = try? found.require(.claude) else { return [] }
    let environment = claudeEnvironment(configDirectory: configDirectory, path: found.pathVariable)
    let output = try await Subprocess.run(
      executable: claude.path, arguments: ["agents", "--json"], environment: environment, timeout: .seconds(10))
    guard output.status == 0 else {
      throw AgentSessionsError.listFailed(.claudeCode, output.standardErrorText.isEmpty ? "status \(output.status)" : output.standardErrorText)
    }
    let config = ClaudeSessions.configDirectory(environment["CLAUDE_CONFIG_DIR"], home: NSHomeDirectory())
    return try ClaudeSessions.parseAgents(output.standardOutput).map { session in
      var session = session
      session.cwd = CodexSessions.canonical(session.cwd)
      session.configDirectory = configDirectory
      if let data = FileManager.default.contents(
        atPath: ClaudeSessions.registryPath(pid: session.pid, configDirectory: config))
      {
        ClaudeSessions.addRegistry(data, to: &session)
      }
      return session
    }
  }

  /// Codex's sessions: those on the background server of the default home, and of the session's own home if
  /// it has one, then those running in their own process, under any home. A thread is listed once, with the
  /// server's status when the server hosts it. A server that is missing or silent hides nothing else.
  private static func listCodex(configDirectory: String?) throws -> [LiveSession] {
    let defaultHome = CodexSessions.canonical(
      CodexSessions.home(ProcessInfo.processInfo.environment["CODEX_HOME"], home: NSHomeDirectory()))
    var homes = [defaultHome]
    if let configDirectory, SessionEnvironment.isPlausiblePath(configDirectory) {
      let home = CodexSessions.canonical(configDirectory)
      if home != defaultHome { homes.append(home) }
    }
    var hosted: [LiveSession] = []
    for home in homes {
      do {
        hosted += try CodexDaemon.sessions(home: home, defaultHome: defaultHome)
      } catch {
        // A server that stops answering partway may hide the tied session, so nothing is listed as complete.
        throw AgentSessionsError.listFailed(.codex, "The background server in \(home) stopped answering.")
      }
    }
    return merged(hosted: hosted, inProcess: CodexSessions.live(defaultHome: defaultHome))
  }

  /// Sessions from the background server first, then those running in their own process, each thread once.
  /// Working directories have symlinks resolved.
  static func merged(hosted: [LiveSession], inProcess: [LiveSession]) -> [LiveSession] {
    var seen = Set<String>()
    return (hosted.map { session in
      var session = session
      session.cwd = CodexSessions.canonical(session.cwd)
      return session
    } + inProcess).filter { seen.insert($0.id).inserted }
  }

  /// This process's environment for `claude`, with the session's configuration folder when it has its own.
  /// The variables that name the session `claude` would otherwise think it runs in are removed. `path` is the
  /// `PATH` the tools were found with: an app opened from Finder has launchd's minimal one, which misses
  /// `node` for an npm-installed `claude`.
  static func claudeEnvironment(
    configDirectory: String?, path: String?, base: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String: String] {
    var environment = base
    if let path { environment["PATH"] = path }
    for name in ["CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDECODE"] {
      environment[name] = nil
    }
    if let configDirectory { environment["CLAUDE_CONFIG_DIR"] = configDirectory }
    return environment
  }

  /// This process's environment for `codex`, with the session's `CODEX_HOME` when it has its own. The variables
  /// that name the session or sandbox `codex` would otherwise think it runs in are removed. `path` is the `PATH`
  /// the tools were found with, as for `claude`: an npm-installed `codex` is a `node` script.
  static func codexEnvironment(
    codexHome: String?, path: String?, base: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String: String] {
    var environment = base
    if let path { environment["PATH"] = path }
    for name in ["CODEX_THREAD_ID", "CODEX_SESSION_ID", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED"] {
      environment[name] = nil
    }
    if let codexHome { environment["CODEX_HOME"] = codexHome }
    return environment
  }
}

public enum AgentSessionsError: Error, Equatable, Sendable, LocalizedError {
  /// Listing an agent's sessions failed.
  case listFailed(AgentKind, String)
  case queueFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .listFailed(.claudeCode, detail): "claude agents failed: \(detail)"
    case let .listFailed(.codex, detail): "Reading Codex's sessions failed: \(detail)"
    case let .queueFailed(detail): "codex queue failed: \(detail)"
    }
  }
}

extension DependencyValues {
  public var agentSessions: AgentSessionsClient {
    get { self[AgentSessionsClient.self] }
    set { self[AgentSessionsClient.self] = newValue }
  }
}

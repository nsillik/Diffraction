import Dependencies
import Foundation
import Git
import IssueReporting

/// Finds running Claude Code sessions and pushes prompts into them, through Dependencies so tests never
/// reach a real session.
public struct AgentSessionsClient: Sendable {
  /// Live sessions from `claude agents --json`, each with what its registry entry adds. Working directories
  /// have symlinks resolved. `configDirectory` is the `CLAUDE_CONFIG_DIR` the sessions run under, if any.
  public var list: @Sendable (_ configDirectory: String?) async throws -> [ClaudeSession]
  /// The version of the installed `claude`, used when a session's registry entry gives none.
  public var installedVersion: @Sendable () async -> ClaudeVersion?
  /// Writes a prompt into an inbox socket, if the process listening on it is `pid`, the session's own.
  public var push: @Sendable (_ text: String, _ socketPath: String, _ pid: Int32) async throws -> Void

  public init(
    list: @escaping @Sendable (_ configDirectory: String?) async throws -> [ClaudeSession],
    installedVersion: @escaping @Sendable () async -> ClaudeVersion?,
    push: @escaping @Sendable (_ text: String, _ socketPath: String, _ pid: Int32) async throws -> Void
  ) {
    self.list = list
    self.installedVersion = installedVersion
    self.push = push
  }
}

extension AgentSessionsClient: DependencyKey {
  public static var liveValue: AgentSessionsClient {
    AgentSessionsClient(
      list: { configDirectory in
        @Dependency(\.tools) var tools
        let claude = try await tools.environment().require(.claude)
        let environment = claudeEnvironment(configDirectory: configDirectory)
        let output = try await Subprocess.run(
          executable: claude.path, arguments: ["agents", "--json"], environment: environment,
          timeout: .seconds(10))
        guard output.status == 0 else {
          throw AgentSessionsError.listFailed(output.standardErrorText.isEmpty ? "status \(output.status)" : output.standardErrorText)
        }
        let config = ClaudeSessions.configDirectory(environment["CLAUDE_CONFIG_DIR"], home: NSHomeDirectory())
        return try ClaudeSessions.parseAgents(output.standardOutput).map { session in
          var session = session
          session.cwd = canonical(session.cwd)
          if let data = FileManager.default.contents(
            atPath: ClaudeSessions.registryPath(pid: session.pid, configDirectory: config))
          {
            ClaudeSessions.addRegistry(data, to: &session)
          }
          return session
        }
      },
      installedVersion: {
        @Dependency(\.tools) var tools
        guard let claude = try? await tools.environment().require(.claude),
          let output = try? await Subprocess.run(
            executable: claude.path, arguments: ["--version"], environment: claudeEnvironment(configDirectory: nil),
            timeout: .seconds(10)),
          output.status == 0
        else { return nil }
        return ClaudeVersion(String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
      },
      push: { text, path, pid in
        // The write can block for its timeout on a session that stops reading, so it gets its own thread.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
          DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { () throws(InboxError) in try InboxSocket.push(text, to: path, listenerPID: pid) })
          }
        }
      }
    )
  }

  /// Fails loudly, so a test that forgets to replace it never lists or messages a real session.
  public static var testValue: AgentSessionsClient {
    AgentSessionsClient(
      list: { _ in
        reportIssue("AgentSessionsClient.list is not set in this test.")
        throw AgentSessionsError.listFailed("Not available in tests.")
      },
      installedVersion: {
        reportIssue("AgentSessionsClient.installedVersion is not set in this test.")
        return nil
      },
      push: { _, _, _ in
        reportIssue("AgentSessionsClient.push is not set in this test.")
        throw AgentSessionsError.listFailed("Not available in tests.")
      }
    )
  }

  /// This process's environment for `claude`, with the session's configuration folder when it has its own.
  /// The variables that name the session `claude` would otherwise think it runs in are removed.
  static func claudeEnvironment(configDirectory: String?) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    for name in ["CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDECODE"] {
      environment[name] = nil
    }
    if let configDirectory { environment["CLAUDE_CONFIG_DIR"] = configDirectory }
    return environment
  }

  private static func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}

public enum AgentSessionsError: Error, Equatable, Sendable, LocalizedError {
  case listFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .listFailed(detail): "claude agents failed: \(detail)"
    }
  }
}

extension DependencyValues {
  public var agentSessions: AgentSessionsClient {
    get { self[AgentSessionsClient.self] }
    set { self[AgentSessionsClient.self] = newValue }
  }
}

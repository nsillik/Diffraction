import Dependencies
import Foundation

/// Looks up `git`, `gh`, `claude`, and `codex`, through Dependencies so tests and previews can replace it.
public struct ToolsClient: Sendable {
  /// The current tool environment. The live values compute it once and cache it.
  public var environment: @Sendable () async -> ToolEnvironment
  /// Looks every tool up again, for example after the user changes an override in settings.
  public var refresh: @Sendable () async -> ToolEnvironment

  public init(
    environment: @escaping @Sendable () async -> ToolEnvironment,
    refresh: @escaping @Sendable () async -> ToolEnvironment
  ) {
    self.environment = environment
    self.refresh = refresh
  }
}

extension ToolsClient: DependencyKey {
  /// Searches this process's own `PATH`, then known locations. This suits the CLI, which runs in the user's shell.
  public static var liveValue: ToolsClient { .processEnvironment(overrides: { [:] }) }

  /// A fixed environment in which every tool is missing, so a test that forgets to set tools fails clearly.
  public static var testValue: ToolsClient {
    let environment = ToolLocator.environment(
      searchPath: [], pathSource: .processEnvironment, isExecutable: { _ in false })
    return ToolsClient(environment: { environment }, refresh: { environment })
  }

  /// Searches the process's `PATH`.
  public static func processEnvironment(overrides: @escaping @Sendable () -> [Tool: String]) -> ToolsClient {
    let cache = ToolEnvironmentCache {
      let path = ToolLocator.splitPath(ProcessInfo.processInfo.environment["PATH"] ?? "")
      return ToolLocator.environment(
        searchPath: path.isEmpty ? ToolLocator.minimalPath : path,
        pathSource: .processEnvironment,
        overrides: overrides()
      )
    }
    return ToolsClient(environment: { await cache.value() }, refresh: { await cache.refresh() })
  }

  /// Reads `PATH` from the user's login shell once, then searches it. This suits the app, which launchd
  /// starts with a minimal `PATH`.
  public static func loginShell(overrides: @escaping @Sendable () -> [Tool: String]) -> ToolsClient {
    let shellPath = LoginShellPathCache()
    let cache = ToolEnvironmentCache {
      let (path, source) = await shellPath.value()
      return ToolLocator.environment(searchPath: path, pathSource: source, overrides: overrides())
    }
    return ToolsClient(environment: { await cache.value() }, refresh: { await cache.refresh() })
  }

  /// A fixed environment, for tests and previews.
  public static func constant(_ environment: ToolEnvironment) -> ToolsClient {
    ToolsClient(environment: { environment }, refresh: { environment })
  }
}

extension DependencyValues {
  public var tools: ToolsClient {
    get { self[ToolsClient.self] }
    set { self[ToolsClient.self] = newValue }
  }
}

/// Computes a tool environment once and shares the result with concurrent callers.
private actor ToolEnvironmentCache {
  private let compute: @Sendable () async -> ToolEnvironment
  private var task: Task<ToolEnvironment, Never>?

  init(compute: @escaping @Sendable () async -> ToolEnvironment) {
    self.compute = compute
  }

  func value() async -> ToolEnvironment {
    if let task { return await task.value }
    let task = Task { await compute() }
    self.task = task
    return await task.value
  }

  func refresh() async -> ToolEnvironment {
    let task = Task { await compute() }
    self.task = task
    return await task.value
  }
}

/// Runs the login shell once per process. Refreshing tools re-reads overrides, not the shell.
private actor LoginShellPathCache {
  private var task: Task<([String], ToolEnvironment.PathSource), Never>?

  func value() async -> ([String], ToolEnvironment.PathSource) {
    if let task { return await task.value }
    let task = Task {
      let shell = ToolLocator.userShell()
      switch await ToolLocator.loginShellPath(shell: shell) {
      case let .success(path):
        return (path, ToolEnvironment.PathSource.loginShell(shell: shell))
      case let .failure(error):
        return (ToolLocator.minimalPath, ToolEnvironment.PathSource.fallback(reason: error.description))
      }
    }
    self.task = task
    return await task.value
  }
}

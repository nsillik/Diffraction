import Darwin
import Foundation

/// An external command-line tool that Diffraction runs.
public enum Tool: String, CaseIterable, Sendable, Codable {
  case git
  case gh
  case claude
  case codex

  public var displayName: String { rawValue }
}

/// How a tool's path was found.
public enum ToolSource: Sendable, Equatable {
  /// The user set the path in settings.
  case override
  /// A directory on the search path (the login shell's `PATH`, or the CLI's own `PATH`).
  case searchPath
  /// A known install location outside the search path.
  case knownLocation
}

/// A tool that was found.
public struct ResolvedTool: Sendable, Equatable {
  public var tool: Tool
  public var path: String
  public var source: ToolSource

  public init(tool: Tool, path: String, source: ToolSource) {
    self.tool = tool
    self.path = path
    self.source = source
  }
}

/// A tool that could not be used. The message always names the tool.
public enum ToolError: Error, Equatable, Sendable, LocalizedError {
  /// The tool is not on the search path or in any known location.
  case notFound(Tool, searched: [String])
  /// The user's override does not point at an executable file.
  case overrideNotExecutable(Tool, path: String)

  public var tool: Tool {
    switch self {
    case let .notFound(tool, _), let .overrideNotExecutable(tool, _): tool
    }
  }

  public var errorDescription: String? {
    switch self {
    case let .notFound(tool, _):
      "\(tool.displayName) was not found. Install it, or set its path in Diffraction's settings."
    case let .overrideNotExecutable(tool, path):
      "The \(tool.displayName) path set in Diffraction's settings is not an executable file: \(path)"
    }
  }

  public var searchedDirectories: [String] {
    if case let .notFound(_, searched) = self { return searched }
    return []
  }
}

/// The result of looking up every tool once.
public struct ToolEnvironment: Sendable, Equatable {
  /// The directories searched first: the login shell's `PATH`, or the CLI's own.
  public var searchPath: [String]
  /// The `PATH` that child processes get. It is the search path plus any known locations not already on it.
  public var path: [String]
  /// Where the search path came from, for display.
  public var pathSource: PathSource
  public var tools: [Tool: Result<ResolvedTool, ToolError>]

  public enum PathSource: Sendable, Equatable {
    case loginShell(shell: String)
    case processEnvironment
    /// The login shell could not be read; only the fallback `PATH` and known locations were searched.
    case fallback(reason: String)
  }

  public init(
    searchPath: [String], path: [String], pathSource: PathSource, tools: [Tool: Result<ResolvedTool, ToolError>]
  ) {
    self.searchPath = searchPath
    self.path = path
    self.pathSource = pathSource
    self.tools = tools
  }

  /// The resolved tool, or an error that names it.
  public func require(_ tool: Tool) throws(ToolError) -> ResolvedTool {
    switch tools[tool] ?? .failure(.notFound(tool, searched: path)) {
    case let .success(resolved): return resolved
    case let .failure(error): throw error
    }
  }

  /// The `PATH` value for child processes.
  public var pathVariable: String { path.joined(separator: ":") }
}

/// Finds `git`, `gh`, `claude`, and `codex` (see docs/tech-stack.md, "Finding tools").
///
/// An app launched from Finder or the Dock gets a minimal `PATH`, so the app reads `PATH` from a login
/// shell once and then probes known install locations. The CLI uses its own `PATH` the same way.
public enum ToolLocator {
  /// The `PATH` a GUI app gets from launchd.
  public static let minimalPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

  /// Install locations probed after the search path, in order. `~` is the user's home directory.
  public static let knownLocations = [
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "~/.local/bin",
    "~/bin",
    "~/.claude/local",
    "~/.local/share/mise/shims",
    "~/.bun/bin",
    "~/.volta/bin",
    "/usr/bin",
  ]

  /// Resolves one tool. Pure apart from `isExecutable`, so tests can supply a fake file system.
  public static func resolve(
    _ tool: Tool,
    override: String?,
    searchPath: [String],
    home: String,
    isExecutable: (String) -> Bool = ToolLocator.isExecutableFile
  ) -> Result<ResolvedTool, ToolError> {
    if let override = override?.trimmingCharacters(in: .whitespaces), !override.isEmpty {
      let path = expandingTilde(override, home: home)
      guard isExecutable(path) else { return .failure(.overrideNotExecutable(tool, path: path)) }
      return .success(ResolvedTool(tool: tool, path: path, source: .override))
    }
    var searched: [String] = []
    for directory in searchPath.map({ expandingTilde($0, home: home) }) where !searched.contains(directory) {
      searched.append(directory)
      let candidate = (directory as NSString).appendingPathComponent(tool.rawValue)
      if isExecutable(candidate) { return .success(ResolvedTool(tool: tool, path: candidate, source: .searchPath)) }
    }
    for directory in knownLocations.map({ expandingTilde($0, home: home) }) where !searched.contains(directory) {
      searched.append(directory)
      let candidate = (directory as NSString).appendingPathComponent(tool.rawValue)
      if isExecutable(candidate) { return .success(ResolvedTool(tool: tool, path: candidate, source: .knownLocation)) }
    }
    return .failure(.notFound(tool, searched: searched))
  }

  /// Resolves every tool against a search path.
  public static func environment(
    searchPath: [String],
    pathSource: ToolEnvironment.PathSource,
    overrides: [Tool: String] = [:],
    home: String = NSHomeDirectory(),
    isExecutable: (String) -> Bool = ToolLocator.isExecutableFile
  ) -> ToolEnvironment {
    var tools: [Tool: Result<ResolvedTool, ToolError>] = [:]
    for tool in Tool.allCases {
      tools[tool] = resolve(
        tool, override: overrides[tool], searchPath: searchPath, home: home, isExecutable: isExecutable)
    }
    var path: [String] = []
    for directory in (searchPath + knownLocations).map({ expandingTilde($0, home: home) })
    where !directory.isEmpty && !path.contains(directory) {
      path.append(directory)
    }
    return ToolEnvironment(
      searchPath: searchPath.map { expandingTilde($0, home: home) }, path: path, pathSource: pathSource, tools: tools)
  }

  /// Splits a `PATH` value, dropping empty and relative entries.
  public static func splitPath(_ value: String) -> [String] {
    value.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") || $0.hasPrefix("~") }
  }

  public static func isExecutableFile(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
      return false
    }
    return access(path, X_OK) == 0
  }

  static func expandingTilde(_ path: String, home: String) -> String {
    if path == "~" { return home }
    if path.hasPrefix("~/") { return home + path.dropFirst() }
    return path
  }
}

// MARK: - Login shell

extension ToolLocator {
  static let pathMarker = "__DIFFRACTION_PATH__"

  /// The command that prints `PATH` between markers, for a given shell.
  static func printPathCommand(shell: String) -> String {
    if (shell as NSString).lastPathComponent == "fish" {
      return "printf '%s%s%s' \(pathMarker) (string join : $PATH) \(pathMarker)"
    }
    return "printf '%s%s%s' \(pathMarker) \"$PATH\" \(pathMarker)"
  }

  /// Extracts the `PATH` printed between markers, ignoring anything a shell's startup files print.
  static func parsePathOutput(_ output: String) -> [String]? {
    let parts = output.components(separatedBy: pathMarker)
    guard parts.count >= 3 else { return nil }
    let path = splitPath(parts[parts.count - 2])
    return path.isEmpty ? nil : path
  }

  /// The user's login shell from the user database, which is right even when `SHELL` is unset.
  public static func userShell() -> String {
    if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
      let value = String(cString: shell)
      if !value.isEmpty { return value }
    }
    return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
  }

  /// Reads `PATH` from an interactive login shell, so settings in `.zshrc` as well as `.zprofile` count.
  ///
  /// Startup files can print text or hang, so the value is read between markers with a time limit.
  public static func loginShellPath(
    shell: String = ToolLocator.userShell(),
    timeout: Duration = .seconds(5)
  ) async -> Result<[String], LoginShellError> {
    var environment = ProcessInfo.processInfo.environment
    environment["TERM"] = "dumb"
    // Keeps prompt themes and plugin managers from doing interactive work.
    environment["DIFFRACTION_PATH_PROBE"] = "1"
    do {
      let output = try await Subprocess.run(
        executable: shell,
        arguments: ["-l", "-i", "-c", printPathCommand(shell: shell)],
        environment: environment,
        timeout: timeout
      )
      guard let path = parsePathOutput(String(decoding: output.standardOutput, as: UTF8.self)) else {
        return .failure(.noPathPrinted(shell: shell, status: output.status))
      }
      return .success(path)
    } catch SubprocessError.timedOut {
      return .failure(.timedOut(shell: shell))
    } catch {
      return .failure(.launchFailed(shell: shell))
    }
  }

  public enum LoginShellError: Error, Equatable, Sendable, CustomStringConvertible {
    case timedOut(shell: String)
    case launchFailed(shell: String)
    case noPathPrinted(shell: String, status: Int32)

    public var description: String {
      switch self {
      case let .timedOut(shell): "\(shell) did not print PATH within the time limit"
      case let .launchFailed(shell): "\(shell) could not be started"
      case let .noPathPrinted(shell, status): "\(shell) exited with status \(status) without printing PATH"
      }
    }
  }
}

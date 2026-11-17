import Foundation

/// The Claude Code session a command runs in, as Claude Code tells its shell commands and MCP servers.
///
/// Claude Code exports `CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_MESSAGING_SOCKET` to the commands it runs,
/// and a session started with `CLAUDE_CONFIG_DIR` keeps its registry and agent list there. The CLI passes
/// these to the app only inside a handoff token file, so a `diffraction://` link from elsewhere can never
/// choose where a review is pushed (see docs/agentic-features.md, "Choosing the session").
public struct SessionEnvironment: Codable, Hashable, Sendable {
  /// The session's UUID, from `CLAUDE_CODE_SESSION_ID`.
  public var id: String
  /// The session's inbox socket, from `CLAUDE_CODE_MESSAGING_SOCKET`.
  public var socketPath: String?
  /// Claude Code's configuration folder, from `CLAUDE_CONFIG_DIR`, when it is not the default.
  public var configDirectory: String?

  public init(id: String, socketPath: String? = nil, configDirectory: String? = nil) {
    self.id = id
    self.socketPath = socketPath
    self.configDirectory = configDirectory
  }

  /// The session a process runs in, or nil outside Claude Code. Values that could not be real are dropped.
  public init?(environment: [String: String]) {
    guard let id = environment["CLAUDE_CODE_SESSION_ID"], Self.isPlausibleID(id) else { return nil }
    self.id = id
    socketPath = environment["CLAUDE_CODE_MESSAGING_SOCKET"].flatMap { Self.isPlausibleSocketPath($0) ? $0 : nil }
    configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { Self.isPlausiblePath($0) ? $0 : nil }
  }

  /// A session id is a short run of letters, digits, and dashes, such as a UUID.
  public static func isPlausibleID(_ id: String) -> Bool {
    (1...128).contains(id.utf8.count)
      && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0)) }
  }

  /// An absolute path with no control characters.
  static func isPlausiblePath(_ path: String) -> Bool {
    path.hasPrefix("/") && path.utf8.count < 4096
      && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }

  /// A Unix socket path must fit `sockaddr_un`, which holds 104 bytes with the terminator on macOS.
  static func isPlausibleSocketPath(_ path: String) -> Bool {
    isPlausiblePath(path) && path.utf8.count < 104
  }
}

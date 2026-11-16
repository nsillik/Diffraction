import Darwin
import Foundation
import Synchronization
import Testing

@testable import AgentInterface

/// `diffraction setup claude`, against a temporary home folder and a stand-in for `claude mcp`, which edits
/// `.claude.json` as the real one does. Nothing here touches the real configuration.
@Suite final class ClaudeSetupTests {
  let home: URL
  let calls = Calls()

  /// The `claude` commands setup ran.
  final class Calls: Sendable {
    private let value = Mutex<[[String]]>([])
    func append(_ call: [String]) { value.withLock { $0.append(call) } }
    func withLock<T>(_ body: ([[String]]) -> T) -> T { value.withLock { body($0) } }
  }

  init() throws {
    home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ClaudeSetupTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: home)
  }

  func setup(command: String = "/Apps/Diffraction.app/Contents/Helpers/diffraction") -> ClaudeSetup {
    let config = home.appendingPathComponent(".claude.json")
    let calls = calls
    return ClaudeSetup(locations: .init(home: home, configDirectory: nil), command: command) { arguments in
      calls.append(arguments)
      var object = (try? JSONSerialization.jsonObject(with: Data(contentsOf: config))) as? [String: Any] ?? [:]
      var servers = object["mcpServers"] as? [String: Any] ?? [:]
      switch Array(arguments.prefix(2)) {
      case ["mcp", "add"]:
        let split = try #require(arguments.firstIndex(of: "--"))
        servers[arguments[split - 1]] = ["type": "stdio", "command": arguments[split + 1], "args": Array(arguments[(split + 2)...])]
      case ["mcp", "remove"]:
        servers[arguments.last!] = nil
      default:
        return (1, "unknown")
      }
      object["mcpServers"] = servers
      try JSONSerialization.data(withJSONObject: object).write(to: config)
      return (0, "")
    }
  }

  func settings() throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".claude/settings.json"))) as? [String: Any])
  }

  @Test func aFreshSetupRegistersAndAllows() async throws {
    let setup = setup()
    let plan = try setup.plan()
    #expect(plan.server == .add)
    #expect(plan.missingEntries == ClaudeSetup.allowEntries)
    #expect(setup.describe(plan).contains("running: /Apps/Diffraction.app/Contents/Helpers/diffraction mcp"))

    try await setup.apply(plan)
    #expect(calls.withLock { $0 } == [["mcp", "add", "--scope", "user", "diffraction", "--", "/Apps/Diffraction.app/Contents/Helpers/diffraction", "mcp"]])
    let allow = (try settings()["permissions"] as? [String: Any])?["allow"] as? [String]
    #expect(allow == ClaudeSetup.allowEntries)
  }

  @Test func runningTwiceChangesNothing() async throws {
    let setup = setup()
    try await setup.apply(try setup.plan())
    let again = try setup.plan()
    #expect(again.isEmpty)
    #expect(setup.describe(again).contains("already set up"))
    try await setup.apply(again)
    #expect(calls.withLock { $0.count } == 1)
  }

  @Test func existingSettingsAreMergedAndKept() async throws {
    let original = #"{"model": "opus", "permissions": {"allow": ["Bash(git status:*)", "mcp__diffraction__reply"], "deny": ["Read(.env)"]}}"#
    try Data(original.utf8).write(to: home.appendingPathComponent(".claude/settings.json"))
    let setup = setup()
    let plan = try setup.plan()
    #expect(!plan.missingEntries.contains("mcp__diffraction__reply"))
    try await setup.apply(plan)

    let merged = try settings()
    #expect(merged["model"] as? String == "opus")
    let permissions = try #require(merged["permissions"] as? [String: Any])
    #expect(permissions["deny"] as? [String] == ["Read(.env)"])
    let allow = try #require(permissions["allow"] as? [String])
    #expect(allow.prefix(2) == ["Bash(git status:*)", "mcp__diffraction__reply"])
    #expect(Set(allow).isSuperset(of: ClaudeSetup.allowEntries))
    #expect(allow.count == Set(allow).count)
    let backup = try String(contentsOf: setup.backupURL, encoding: .utf8)
    #expect(backup == original)
  }

  @Test func anOldRegistrationIsReplaced() async throws {
    try await setup(command: "/Old/diffraction").apply(try setup(command: "/Old/diffraction").plan())
    let setup = setup()
    let plan = try setup.plan()
    #expect(plan.server == .update(from: "/Old/diffraction mcp"))
    try await setup.apply(plan)
    #expect(calls.withLock { $0.suffix(2).map { $0.prefix(2) } } == [["mcp", "remove"], ["mcp", "add"]])
    #expect(try setup.plan().server == nil)
  }

  @Test func aMalformedSettingsFileIsLeftAlone() async throws {
    try Data("[1, 2]".utf8).write(to: home.appendingPathComponent(".claude/settings.json"))
    #expect(throws: SetupError.self) { try setup().plan() }
  }

  /// Settings kept in a dotfiles repository and linked: the linked file changes, keeps its mode, and stays
  /// linked, and the backup is a real copy (the review of pull request 15).
  @Test func aLinkedSettingsFileIsEditedWhereItLives() async throws {
    let dotfiles = home.appendingPathComponent("dotfiles/settings.json")
    try FileManager.default.createDirectory(at: dotfiles.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original = "{\n  \"env\": {\"TOKEN\": \"secret\"},\n  \"x\": 0.1\n}\n"
    try Data(original.utf8).write(to: dotfiles)
    chmod(dotfiles.path, 0o600)
    let link = home.appendingPathComponent(".claude/settings.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dotfiles)

    let setup = setup()
    try await setup.apply(try setup.plan())

    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == dotfiles.path)
    let mode = try FileManager.default.attributesOfItem(atPath: dotfiles.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let edited = try String(contentsOf: dotfiles, encoding: .utf8)
    #expect(edited.contains("\"x\": 0.1\n"))
    #expect(edited.contains("mcp__diffraction__reply"))
    let backup = setup.backupURL.path
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: backup)) == nil)
    #expect(try String(contentsOfFile: backup, encoding: .utf8) == original)
    #expect(try FileManager.default.attributesOfItem(atPath: backup)[.posixPermissions] as? Int == 0o600)
    #expect(try setup.plan().isEmpty)
  }

  /// An unexpected value in the allow list is kept, with everything else.
  @Test func oddAllowEntriesAreKept() async throws {
    let original = #"{"permissions": {"allow": ["Bash(ls:*)", "Read(~/notes/**)", {"odd": 1}], "deny": []}}"#
    try Data(original.utf8).write(to: home.appendingPathComponent(".claude/settings.json"))
    let setup = setup()
    try await setup.apply(try setup.plan())
    let allow = try #require((try settings()["permissions"] as? [String: Any])?["allow"] as? [Any])
    #expect(allow.prefix(2).compactMap { $0 as? String } == ["Bash(ls:*)", "Read(~/notes/**)"])
    #expect(allow.contains { ($0 as? [String: Any])?["odd"] as? Int == 1 })
    #expect(Set(allow.compactMap { $0 as? String }).isSuperset(of: ClaudeSetup.allowEntries))
  }

  @Test(arguments: [#"{"permissions": ["Bash(ls:*)"]}"#, #"{"permissions": {"allow": "Bash(ls:*)"}}"#])
  func anUnexpectedShapeIsLeftAlone(text: String) throws {
    try Data(text.utf8).write(to: home.appendingPathComponent(".claude/settings.json"))
    #expect(throws: SetupError.self) { try setup().plan() }
  }

  /// With CLAUDE_CONFIG_DIR set, Claude Code reads both files there, so setup does too.
  @Test func theConfigDirectoryIsHonoured() {
    let locations = ClaudeSetup.Locations(home: home, configDirectory: "/tmp/cfg")
    #expect(locations.config.path == "/tmp/cfg/.claude.json")
    #expect(locations.settings.path == "/tmp/cfg/settings.json")
    let plain = ClaudeSetup.Locations(home: home, configDirectory: "")
    #expect(plain.settings == home.appendingPathComponent(".claude/settings.json"))
  }

  @Test func aFailingClaudeIsReported() async throws {
    let failing = ClaudeSetup(locations: .init(home: home, configDirectory: nil), command: "/x") { _ in (1, "not logged in") }
    await #expect(throws: SetupError.claudeFailed("mcp add --scope user diffraction -- /x mcp", "not logged in")) {
      try await failing.apply(try failing.plan())
    }
  }
}

import Foundation
import Synchronization
import Testing

@testable import AgentInterface

/// `diffraction setup codex`, against a temporary Codex home and a stand-in for `codex mcp`, which answers as
/// Codex 0.174.0 does. Nothing here touches the real configuration or runs Codex.
@Suite final class CodexSetupTests {
  let home: URL
  let calls = ClaudeSetupTests.Calls()
  /// The registered server's command and arguments, as the stand-in keeps it.
  let registered = Registered()

  final class Registered: Sendable {
    private let value = Mutex<[String]?>(nil)
    func withLock<T>(_ body: (inout [String]?) -> T) -> T { value.withLock { body(&$0) } }
  }

  init() throws {
    home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("CodexSetupTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: home)
  }

  func setup(command: String = "/Users/me/.local/bin/diffraction") -> CodexSetup {
    let calls = calls
    let registered = registered
    return CodexSetup(home: home, command: command) { arguments in
      calls.append(arguments)
      switch Array(arguments.prefix(2)) {
      case ["mcp", "get"]:
        guard let server = registered.withLock({ $0 }) else {
          return (1, "Error: No MCP server named 'diffraction' found.\n")
        }
        let transport: [String: Any] = [
          "type": "stdio", "command": server[0], "args": Array(server.dropFirst()), "env": NSNull(), "cwd": NSNull(),
        ]
        let object: [String: Any] = ["name": "diffraction", "enabled": true, "transport": transport]
        return (0, String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
      case ["mcp", "add"]:
        let split = try #require(arguments.firstIndex(of: "--"))
        registered.withLock { $0 = Array(arguments[(split + 1)...]) }
        return (0, "Added global MCP server 'diffraction'.\n")
      default:
        return (2, "unknown")
      }
    }
  }

  @Test func aFreshSetupRegistersAndWritesTheRules() async throws {
    let setup = setup()
    let plan = try await setup.plan()
    #expect(plan == CodexSetup.Plan(server: .add, rules: .create))
    let description = setup.describe(plan)
    #expect(description.contains("Register the MCP server \"diffraction\""))
    #expect(description.contains("/Users/me/.local/bin/diffraction mcp"))
    #expect(description.contains(setup.rulesURL.path))

    try await setup.apply(plan)
    #expect(registered.withLock { $0 } == ["/Users/me/.local/bin/diffraction", "mcp"])
    #expect(try String(contentsOf: setup.rulesURL, encoding: .utf8) == CodexSetup.rules)
    #expect(CodexSetup.rules.contains(#"pattern = ["diffraction", ["review", "thread", "reply", "addressed", "comment"]]"#))
  }

  /// A registration made by hand with the same command counts as done.
  @Test func anIdenticalRegistrationIsAlreadyDone() async throws {
    registered.withLock { $0 = ["/Users/me/.local/bin/diffraction", "mcp"] }
    let setup = setup()
    #expect(try await setup.plan() == CodexSetup.Plan(server: nil, rules: .create))
    try await setup.apply(try await setup.plan())

    let again = try await setup.plan()
    #expect(again.isEmpty)
    #expect(setup.describe(again) == "Codex is already set up for Diffraction. Nothing to change.")
    #expect(calls.withLock { $0.filter { $0.starts(with: ["mcp", "add"]) } }.isEmpty)
  }

  @Test func anOldRegistrationIsReplaced() async throws {
    registered.withLock { $0 = ["/Old/Diffraction.app/Contents/Helpers/diffraction", "mcp"] }
    let setup = setup()
    let plan = try await setup.plan()
    #expect(plan.server == .update(from: "/Old/Diffraction.app/Contents/Helpers/diffraction mcp"))
    try await setup.apply(plan)
    #expect(registered.withLock { $0 } == ["/Users/me/.local/bin/diffraction", "mcp"])
  }

  /// A rules file with other text, such as an older version's, is rewritten whole.
  @Test func anOldRulesFileIsRewritten() async throws {
    registered.withLock { $0 = ["/Users/me/.local/bin/diffraction", "mcp"] }
    let setup = setup()
    try FileManager.default.createDirectory(at: setup.rulesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("# old\n".utf8).write(to: setup.rulesURL)
    let plan = try await setup.plan()
    #expect(plan == CodexSetup.Plan(server: nil, rules: .replace))
    #expect(setup.describe(plan).contains("Rewrite \(setup.rulesURL.path)"))
    try await setup.apply(plan)
    #expect(try await setup.plan().isEmpty)
  }

  @Test func codexFailingIsReported() async throws {
    let failing = CodexSetup(home: home, command: "/x") { _ in (1, "not logged in") }
    await #expect(throws: SetupError.codexFailed("mcp get diffraction --json", "not logged in")) {
      _ = try await failing.plan()
    }
    let garbled = CodexSetup(home: home, command: "/x") { _ in (0, "not json") }
    await #expect(throws: SetupError.unexpectedOutput("codex mcp get diffraction --json", "not json")) {
      _ = try await garbled.plan()
    }
  }

  @Test func theRegisteredCommandIsReadFromCodexsJSON() throws {
    let stdio = #"note\n{"name":"diffraction","transport":{"type":"stdio","command":"/a/diffraction","args":["mcp"]}}"#
    #expect(try CodexSetup.registeredCommand(stdio) == ["/a/diffraction", "mcp"])
    let http = #"{"name":"diffraction","transport":{"type":"streamable_http","url":"http://x"}}"#
    #expect(try CodexSetup.registeredCommand(http) == ["http://x"])
  }

  @Test func theHomeFollowsCodexHome() {
    let user = URL(fileURLWithPath: "/Users/me")
    #expect(CodexSetup.home(environment: [:], home: user).path == "/Users/me/.codex")
    #expect(CodexSetup.home(environment: ["CODEX_HOME": ""], home: user).path == "/Users/me/.codex")
    #expect(CodexSetup.home(environment: ["CODEX_HOME": "/work/codex"], home: user).path == "/work/codex")
  }
}

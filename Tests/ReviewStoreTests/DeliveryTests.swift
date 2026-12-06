import Darwin
import Dependencies
import Foundation
import Testing

@testable import ReviewStore

/// Reading Claude Code's and Codex's sessions, choosing where a send goes, and writing to an inbox socket. Every
/// session and socket here is fake: tests never list or message a real agent session.
@Suite struct SessionEnvironmentTests {
  @Test func readsTheVariablesClaudeCodeExports() {
    let session = SessionEnvironment(environment: [
      "CLAUDE_CODE_SESSION_ID": "5b055c05-cdd0-4880-b4db-f46dec787e03",
      "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/cc-socks/123.sock",
      "CLAUDE_CONFIG_DIR": "/Users/me/.claude-work",
    ])
    #expect(session == SessionEnvironment(
      id: "5b055c05-cdd0-4880-b4db-f46dec787e03", socketPath: "/tmp/cc-socks/123.sock",
      configDirectory: "/Users/me/.claude-work"))
  }

  @Test func readsTheVariablesCodexExports() {
    let session = SessionEnvironment(environment: [
      "CODEX_THREAD_ID": "01a24d36-2633-7791-9b93-80c882dca217", "CODEX_SESSION_ID": "01a24d36-2633-7791-9b93-80c882dca217",
      "CODEX_SANDBOX": "seatbelt", "CODEX_HOME": "/Users/me/.codex-work",
    ])
    #expect(session == SessionEnvironment(
      agent: .codex, id: "01a24d36-2633-7791-9b93-80c882dca217", configDirectory: "/Users/me/.codex-work"))
    #expect(SessionEnvironment(environment: ["CODEX_THREAD_ID": "a b"]) == nil)
  }

  /// A Codex session started from a Claude Code session's shell sees both agents' variables. The nearer agent
  /// process wins, and Claude Code when neither is found.
  @Test func withBothAgentsTheInnermostWins() {
    let environment = ["CLAUDE_CODE_SESSION_ID": "claude-1", "CODEX_THREAD_ID": "codex-1"]
    #expect(SessionEnvironment(environment: environment) { .codex }?.agent == .codex)
    #expect(SessionEnvironment(environment: environment) { .codex }?.id == "codex-1")
    #expect(SessionEnvironment(environment: environment) { .claudeCode }?.id == "claude-1")
    #expect(SessionEnvironment(environment: environment) { nil }?.id == "claude-1")
  }

  /// A handoff token written before Codex was known carries no agent, and its session is Claude Code's.
  @Test func aSessionWithoutAnAgentIsClaudeCodes() throws {
    let decoded = try JSONDecoder().decode(
      SessionEnvironment.self, from: Data(#"{"id":"s1","socketPath":"/tmp/s.sock"}"#.utf8))
    #expect(decoded == SessionEnvironment(agent: .claudeCode, id: "s1", socketPath: "/tmp/s.sock"))
  }

  @Test func validationDropsWhatCouldNotBeReal() {
    #expect(SessionEnvironment(id: "bad id").validated == nil)
    #expect(
      SessionEnvironment(id: "s1", socketPath: "relative.sock", configDirectory: "/a\nb").validated
        == SessionEnvironment(id: "s1"))
    // Codex has no socket, so one is never kept for it.
    #expect(
      SessionEnvironment(agent: .codex, id: "t1", socketPath: "/tmp/s.sock", configDirectory: "/c").validated
        == SessionEnvironment(agent: .codex, id: "t1", configDirectory: "/c"))
  }

  /// The nearest agent process decides. Claude Code installed with npm runs as `node`, and a `node` that is no
  /// known agent stops the walk, so an outer Codex is not taken for it.
  @Test func ancestorsAreRecognized() {
    #expect(SessionEnvironment.ancestor(name: "codex", executable: "/x/codex") { [] } == .agent(.codex))
    #expect(
      SessionEnvironment.ancestor(name: "2.1.334", executable: "/Users/me/.local/share/claude/versions/2.1.334") { [] }
        == .agent(.claudeCode))
    #expect(
      SessionEnvironment.ancestor(name: "node", executable: "/opt/homebrew/bin/node") {
        ["node", "--no-warnings", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"]
      } == .agent(.claudeCode))
    #expect(
      SessionEnvironment.ancestor(name: "node", executable: "/opt/homebrew/bin/node") { ["node", "/opt/homebrew/bin/claude"] }
        == .agent(.claudeCode))
    #expect(
      SessionEnvironment.ancestor(name: "node", executable: "/opt/homebrew/bin/node") { ["node", "/x/server.js"] }
        == .unknownNode)
    #expect(SessionEnvironment.ancestor(name: "zsh", executable: "/bin/zsh") { [] } == nil)
  }

  @Test func processArgumentsAreRead() {
    // KERN_PROCARGS2: a count of 2, the executable path and its padding, then the arguments.
    var bytes: [UInt8] = [2, 0, 0, 0]
    for (text, padding) in [("/bin/node", 3), ("node", 1), ("cli.js", 1), ("PATH=/bin", 1)] {
      bytes += Array(text.utf8)
      bytes += [UInt8](repeating: 0, count: padding)
    }
    #expect(Processes.parseArguments(bytes) == ["node", "cli.js"])
    #expect(!Processes.arguments(getpid()).isEmpty)
  }

  @Test func outsideClaudeCodeThereIsNoSession() {
    #expect(SessionEnvironment(environment: [:]) == nil)
    #expect(SessionEnvironment(environment: ["CLAUDE_CODE_SESSION_ID": ""]) == nil)
  }

  @Test func implausibleValuesAreDropped() {
    #expect(SessionEnvironment(environment: ["CLAUDE_CODE_SESSION_ID": "../../etc"]) == nil)
    #expect(SessionEnvironment(environment: ["CLAUDE_CODE_SESSION_ID": "a b"]) == nil)
    let session = SessionEnvironment(environment: [
      "CLAUDE_CODE_SESSION_ID": "s1",
      "CLAUDE_CODE_MESSAGING_SOCKET": "relative.sock",
      "CLAUDE_CONFIG_DIR": "/a\nb",
    ])
    #expect(session == SessionEnvironment(id: "s1"))
    let long = "/" + String(repeating: "x", count: 104)
    #expect(SessionEnvironment(environment: ["CLAUDE_CODE_SESSION_ID": "s1", "CLAUDE_CODE_MESSAGING_SOCKET": long])?
      .socketPath == nil)
  }
}

@Suite struct HandoffSessionTests {
  let handoff = Handoff(
    directory: temporaryFolder("HandoffSessionTests").appendingPathComponent("Handoff", isDirectory: true))

  @Test func aTokenCarriesTheSessionThatIssuedIt() throws {
    let session = SessionEnvironment(id: "s1", socketPath: "/tmp/cc-socks/1.sock", configDirectory: "/c")
    let token = try handoff.issue(for: "/r", session: session)
    #expect(handoff.redeemGrant(token, for: "/r") == Handoff.Grant(session: session))
    // It works once.
    #expect(handoff.redeemGrant(token, for: "/r") == nil)
  }

  @Test func aTokenCarriesACodexSession() throws {
    let session = SessionEnvironment(agent: .codex, id: "01a24d36-2633", configDirectory: "/codex-home")
    let token = try handoff.issue(for: "/r", session: session)
    #expect(handoff.redeemGrant(token, for: "/r") == Handoff.Grant(session: session))
  }

  @Test func aTokenFromAPlainTerminalCarriesNoSession() throws {
    let token = try handoff.issue(for: "/r")
    #expect(handoff.redeemGrant(token, for: "/r") == Handoff.Grant(session: nil))
  }

  /// The session never travels in the URL, so a link from elsewhere cannot choose one.
  @Test func theURLDoesNotNameTheSession() throws {
    let token = try handoff.issue(for: "/r", session: SessionEnvironment(id: "secret-session", socketPath: "/tmp/s.sock"))
    let url = DiffractionURL.url(for: DiffRequest(repositoryPath: "/r", handoffToken: token)).absoluteString
    #expect(!url.contains("secret-session"))
    #expect(!url.contains("s.sock"))
  }

  @Test func aTamperedSessionIsDroppedButTheTokenStillOpens() throws {
    let token = try handoff.issue(for: "/r")
    let path = handoff.directory.appendingPathComponent(token).path
    let record = #"{"repository":"/r","created":\#(Date().timeIntervalSince1970),"session":{"id":"bad id","socketPath":"/tmp/x.sock"}}"#
    try Data(record.utf8).write(to: URL(fileURLWithPath: path))
    #expect(handoff.redeemGrant(token, for: "/r") == Handoff.Grant(session: nil))
  }
}

@Suite struct ClaudeSessionsTests {
  @Test func parsesTheAgentList() throws {
    let json = """
      [
        {"pid": 101, "cwd": "/repo", "kind": "interactive", "startedAt": 1794431258940,
         "sessionId": "aaaa-1", "name": "fix auth", "status": "waiting", "waitingFor": "permission prompt"},
        {"cwd": "/repo", "kind": "background", "startedAt": 1, "id": "bg1", "state": "done", "sessionId": "gone"},
        {"pid": 102, "cwd": "relative", "sessionId": "bbbb-2", "kind": "interactive", "startedAt": 1},
        {"pid": 103, "cwd": "/repo/sub", "sessionId": "cccc-3", "kind": "interactive", "startedAt": 2, "extra": [1, 2]}
      ]
      """
    let sessions = try ClaudeSessions.parseAgents(Data(json.utf8))
    #expect(sessions.map(\.id) == ["aaaa-1", "cccc-3"])
    let first = try #require(sessions.first)
    #expect(first.pid == 101)
    #expect(first.name == "fix auth")
    #expect(first.isWaitingOnPermission)
    #expect(first.startedAt == Date(timeIntervalSince1970: 1_794_431_258.940))
    #expect(!sessions[1].isWaitingOnPermission)
  }

  @Test func refusesOutputThatIsNotAList() {
    #expect(throws: ClaudeSessionsError.unexpectedOutput) { try ClaudeSessions.parseAgents(Data(#"{"a": 1}"#.utf8)) }
  }

  @Test func theRegistryAddsSocketVersionAndActivity() {
    var session = LiveSession(id: "aaaa-1", pid: 101, cwd: "/repo")
    let registry = #"{"pid": 101, "sessionId": "aaaa-1", "version": "2.1.326", "messagingSocketPath": "/tmp/cc-socks/101.sock", "updatedAt": 1794874482192}"#
    ClaudeSessions.addRegistry(Data(registry.utf8), to: &session)
    #expect(session.socketPath == "/tmp/cc-socks/101.sock")
    #expect(session.version == AgentVersion([2, 1, 326]))
    #expect(session.updatedAt == Date(timeIntervalSince1970: 1_794_874_482.192))
  }

  /// Process ids are reused, so a registry file for another session is ignored.
  @Test func aRegistryForAnotherSessionIsIgnored() {
    var session = LiveSession(id: "aaaa-1", pid: 101, cwd: "/repo")
    let registry = #"{"pid": 101, "sessionId": "other", "messagingSocketPath": "/tmp/cc-socks/101.sock"}"#
    ClaudeSessions.addRegistry(Data(registry.utf8), to: &session)
    #expect(session.socketPath == nil)
  }

  @Test func theConfigurationFolderFollowsClaudeConfigDir() {
    #expect(ClaudeSessions.configDirectory(nil, home: "/Users/me") == "/Users/me/.claude")
    #expect(ClaudeSessions.configDirectory("", home: "/Users/me") == "/Users/me/.claude")
    #expect(ClaudeSessions.configDirectory("/c", home: "/Users/me") == "/c")
    #expect(ClaudeSessions.registryPath(pid: 7, configDirectory: "/c") == "/c/sessions/7.json")
  }

  @Test func versionsCompareByNumber() {
    #expect(AgentVersion("2.1.326 (Claude Code)") == AgentVersion([2, 1, 326]))
    #expect(AgentVersion("2.1.99")! < AgentVersion("2.1.326")!)
    #expect(AgentVersion("2.1") == AgentVersion([2, 1]))
    #expect(AgentVersion("2.1")! < AgentVersion("2.1.1")!)
    #expect(AgentVersion("two") == nil)
    #expect(AgentVersion("2..1") == nil)
    #expect(AgentVersion("codex-cli 0.174.0") == AgentVersion([0, 174, 0]))
    // A prerelease or build compares as its release, so it can be pushed to when untested versions are allowed.
    #expect(AgentVersion("codex-cli 0.175.0-alpha.2") == AgentVersion([0, 175, 0]))
    #expect(AgentVersion("2.1.326+abc (Claude Code)") == AgentVersion([2, 1, 326]))
    #expect(!AgentKind.codex.testedVersions.contains(AgentVersion("0.175.0-alpha.2")!))
    #expect(AgentKind.claudeCode.testedVersions.contains(AgentVersion([2, 1, 325])))
    #expect(AgentKind.claudeCode.testedVersions.contains(AgentVersion([2, 1, 326])))
    #expect(AgentKind.claudeCode.testedVersions.contains(AgentVersion([2, 1, 327])))
    #expect(!AgentKind.claudeCode.testedVersions.contains(AgentVersion([2, 1, 328])))
    #expect(!AgentKind.claudeCode.testedVersions.contains(AgentVersion([2, 1, 324])))
    #expect(AgentKind.codex.testedVersions.contains(AgentVersion([0, 174, 0])))
    #expect(!AgentKind.codex.testedVersions.contains(AgentVersion([0, 175, 0])))
    #expect(AgentKind.codex.testedVersionsDescription == "0.174.0")
    #expect(AgentKind.claudeCode.testedVersionsDescription == "2.1.325 to 2.1.327")
  }
}

/// Codex CLI sessions, found by the session files their processes hold open. The files here are written by
/// the test, and no process is read.
@Suite struct CodexSessionsTests {
  static let meta = #"{"timestamp":"2026-12-06T21:15:24.400Z","type":"session_meta","payload":{"id":"01a24d36-2633-7791-9b93-80c882dca217","timestamp":"2026-12-06T21:15:24.364Z","cwd":"/repo","originator":"codex-tui","cli_version":"0.174.0","source":"cli","thread_source":"user","base_instructions":{"text":"…"}}}"#

  @Test func readsTheSessionFilesFirstLine() throws {
    let meta = try #require(CodexSessions.parseMeta(Data(Self.meta.utf8)))
    #expect(meta.id == "01a24d36-2633-7791-9b93-80c882dca217")
    #expect(meta.cwd == "/repo")
    #expect(meta.isCLI)
    #expect(meta.version == AgentVersion([0, 174, 0]))
    #expect(abs((meta.startedAt?.timeIntervalSince1970 ?? 0) - 1_796_591_724.364) < 0.001)
  }

  /// Subagents, the desktop app, and lines that are not session metadata are not offered.
  @Test func onlyCLISessionsAreOffered() throws {
    let subagent = #"{"type":"session_meta","payload":{"id":"s2","cwd":"/repo","source":{"subagent":{"other":"guardian"}}}}"#
    #expect(CodexSessions.parseMeta(Data(subagent.utf8))?.isCLI == false)
    let desktop = #"{"type":"session_meta","payload":{"id":"s3","cwd":"/repo","source":"vscode"}}"#
    #expect(CodexSessions.parseMeta(Data(desktop.utf8))?.isCLI == false)
    #expect(CodexSessions.parseMeta(Data(#"{"type":"response_item","payload":{"id":"s4","cwd":"/repo"}}"#.utf8)) == nil)
    #expect(CodexSessions.parseMeta(Data(#"{"type":"session_meta","payload":{"id":"s5","cwd":"relative"}}"#.utf8)) == nil)
    #expect(CodexSessions.parseMeta(Data("not json".utf8)) == nil)
  }

  /// The index is appended to, so the last name for a thread wins.
  @Test func theIndexNamesSessions() {
    let index = """
      {"id":"t1","thread_name":"First","updated_at":"2026-12-06T21:15:37Z"}
      not json
      {"id":"t2","thread_name":"Other"}
      {"id":"t1","thread_name":"Renamed","updated_at":"2026-12-06T21:20:00Z"}
      """
    #expect(CodexSessions.parseIndex(Data(index.utf8)) == ["t1": "Renamed", "t2": "Other"])
  }

  /// An MCP server gets no `CODEX_HOME`, so a tool call's thread finds its home by the session file its
  /// server's parent holds.
  @Test func aThreadsHomeComesFromItsHeldFile() {
    let files = [
      "/Users/me/.codex/sessions/2026/12/06/rollout-2026-12-06T16-30-06-01a24d43-9e16.jsonl",
      "/work/codex/sessions/2026/12/06/rollout-2026-12-06T17-02-07-01a24d60-eeb1.jsonl",
    ]
    #expect(CodexSessions.home(ofThread: "01a24d60-eeb1", in: files) == "/work/codex")
    #expect(CodexSessions.home(ofThread: "01a24d43-9e16", in: files) == "/Users/me/.codex")
    #expect(CodexSessions.home(ofThread: "9e16", in: files) == nil)
    #expect(CodexSessions.home(ofThread: "other", in: files) == nil)
  }

  @Test func theHomeComesFromTheSessionFilesPath() {
    #expect(
      CodexSessions.home(ofSessionFile: "/Users/me/.codex/sessions/2026/12/06/rollout-2026-12-06T16-15-24-t1.jsonl")
        == "/Users/me/.codex")
    #expect(CodexSessions.home(ofSessionFile: "/Users/me/.codex/sessions/2026/12/06/history.jsonl") == nil)
    #expect(CodexSessions.home(ofSessionFile: "/Users/me/.codex/archived/2026/12/06/rollout-x.jsonl") == nil)
    #expect(CodexSessions.home(ofSessionFile: "/tmp/rollout-x.jsonl") == nil)
    #expect(CodexSessions.home(nil, home: "/Users/me") == "/Users/me/.codex")
    #expect(CodexSessions.home("/c", home: "/Users/me") == "/c")
  }

  /// A process's open files become sessions: only session files of CLI sessions, once each, with the name
  /// from the index and the home when it is not the default.
  @Test func aProcessesSessionFilesBecomeSessions() {
    let cli = "/Users/me/.codex/sessions/2026/12/06/rollout-a.jsonl"
    let subagent = "/Users/me/.codex/sessions/2026/12/06/rollout-b.jsonl"
    let elsewhere = "/work/codex-home/sessions/2026/12/06/rollout-c.jsonl"
    let lines = [
      cli: Self.meta,
      subagent: #"{"type":"session_meta","payload":{"id":"sub","cwd":"/repo","source":{"subagent":{}}}}"#,
      elsewhere: #"{"type":"session_meta","payload":{"id":"t3","cwd":"/other","source":"cli","cli_version":"0.175.0"}}"#,
    ]
    let sessions = CodexSessions.sessions(
      pid: 42, files: ["/dev/null", cli, subagent, elsewhere, cli, "/Users/me/.codex/log.sqlite"],
      defaultHome: "/Users/me/.codex",
      names: { $0 == "/Users/me/.codex" ? ["01a24d36-2633-7791-9b93-80c882dca217": "Fix auth"] : [:] },
      readFirstLine: { lines[$0].map { Data($0.utf8) } }, modified: { _ in Date(timeIntervalSince1970: 9) })
    #expect(sessions.map(\.id) == ["01a24d36-2633-7791-9b93-80c882dca217", "t3"])
    #expect(sessions.allSatisfy { $0.agent == .codex && $0.pid == 42 && $0.socketPath == nil && $0.status == nil })
    #expect(sessions[0].name == "Fix auth")
    #expect(sessions[0].updatedAt == Date(timeIntervalSince1970: 9))
    #expect(sessions[0].configDirectory == nil)
    #expect(sessions[1].configDirectory == "/work/codex-home")
    #expect(sessions[1].version == AgentVersion([0, 175, 0]))
  }

  @Test func readsAFirstLineLongerThanOneRead() throws {
    let folder = temporaryFolder("CodexSessionsTests")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("rollout.jsonl")
    let long = String(repeating: "x", count: 200_000)
    try Data("\(long)\nsecond line\n".utf8).write(to: file)
    #expect(CodexSessions.readFirstLine(file.path) == Data(long.utf8))
    #expect(CodexSessions.readFirstLine(folder.appendingPathComponent("missing").path) == nil)
  }
}

/// The environment agent commands run in.
@Suite struct AgentCommandEnvironmentTests {
  /// An app opened from Finder has launchd's minimal PATH, which misses `node` for an npm-installed agent.
  @Test func agentCommandsGetTheToolsPath() {
    let base = ["PATH": "/usr/bin:/bin", "CODEX_THREAD_ID": "t", "CODEX_SANDBOX": "seatbelt", "CLAUDE_CODE_SESSION_ID": "s", "HOME": "/h"]
    let codex = AgentSessionsClient.codexEnvironment(codexHome: "/work/codex", path: "/opt/homebrew/bin:/usr/bin", base: base)
    #expect(codex == ["PATH": "/opt/homebrew/bin:/usr/bin", "CODEX_HOME": "/work/codex", "CLAUDE_CODE_SESSION_ID": "s", "HOME": "/h"])
    let claude = AgentSessionsClient.claudeEnvironment(configDirectory: nil, path: "/opt/homebrew/bin:/usr/bin", base: base)
    #expect(claude == ["PATH": "/opt/homebrew/bin:/usr/bin", "CODEX_THREAD_ID": "t", "CODEX_SANDBOX": "seatbelt", "HOME": "/h"])
    #expect(AgentSessionsClient.codexEnvironment(codexHome: nil, path: nil, base: base)["PATH"] == "/usr/bin:/bin")
  }
}

/// Listing every agent at once, through a fake client.
@Suite struct ListingTests {
  static func client(failing: Set<AgentKind> = [], sessions: [LiveSession]) -> AgentSessionsClient {
    AgentSessionsClient(
      list: { agent, _ in
        if failing.contains(agent) { throw AgentSessionsError.listFailed(agent, "broken") }
        return sessions.filter { $0.agent == agent }
      },
      installedVersion: { _ in nil }, push: { _, _ in })
  }

  @Test func listsBothAgentsTogether() async {
    let sessions = [
      LiveSession(agent: .codex, id: "codex", pid: 2, cwd: "/repo"), LiveSession(id: "claude", pid: 1, cwd: "/repo"),
    ]
    let listing = await Self.client(sessions: sessions).listAll()
    #expect(listing.sessions.map(\.id) == ["claude", "codex"])
    #expect(listing.problem == nil)
  }

  /// One agent that cannot be listed hides none of the other's sessions.
  @Test func oneAgentFailingHidesNothingElse() async {
    let sessions = [LiveSession(agent: .codex, id: "codex", pid: 2, cwd: "/repo")]
    let listing = await Self.client(failing: [.claudeCode], sessions: sessions).listAll()
    #expect(listing.sessions.map(\.id) == ["codex"])
    #expect(listing.failures == [.claudeCode: "claude agents failed: broken"])
    #expect(listing.problem == "Claude Code's sessions could not be listed. claude agents failed: broken")
  }

  @Test func eachAgentIsListedUnderItsOwnFolder() async {
    let folders = LockIsolated<[AgentKind: String?]>([:])
    let client = AgentSessionsClient(
      list: { agent, folder in
        folders.withValue { $0[agent] = folder }
        return []
      },
      installedVersion: { _ in nil }, push: { _, _ in })
    _ = await client.listAll(configDirectories: [.claudeCode: "/claude-config"])
    #expect(folders.value[.claudeCode] == .some("/claude-config"))
    #expect(folders.value[.codex] == .some(nil))
  }
}

@Suite struct DeliveryPlanTests {
  static func session(_ id: String, cwd: String = "/repo", active: TimeInterval = 0) -> LiveSession {
    LiveSession(id: id, pid: 1, cwd: cwd, updatedAt: Date(timeIntervalSince1970: active))
  }

  @Test func theTiedSessionComesFirst() {
    let live = [Self.session("a", active: 9), Self.session("tied", active: 1)]
    #expect(DeliveryPlan.plan(tiedSession: "tied", tie: .launch, live: live, worktree: "/repo") == .push(live[1]))
  }

  /// A tied session that has ended, or moved out of the worktree, falls back to matching by directory.
  @Test func aTiedSessionMustBeLiveInTheWorktree() {
    let elsewhere = [Self.session("tied", cwd: "/other"), Self.session("here")]
    #expect(DeliveryPlan.plan(tiedSession: "tied", tie: .reader, live: elsewhere, worktree: "/repo") == .push(elsewhere[1]))
    #expect(DeliveryPlan.plan(tiedSession: "gone", tie: .user, live: [], worktree: "/repo") == .copy(.noSession))
  }

  @Test func oneSessionInTheWorktreeIsPushedTo() {
    let live = [Self.session("a", cwd: "/repo/sub"), Self.session("b", cwd: "/repo2"), Self.session("c", cwd: "/")]
    #expect(DeliveryPlan.plan(tiedSession: nil, tie: nil, live: live, worktree: "/repo") == .push(live[0]))
  }

  @Test func severalSessionsAreOfferedMostRecentFirst() {
    let live = [Self.session("old", active: 1), Self.session("new", active: 5)]
    #expect(DeliveryPlan.plan(tiedSession: nil, tie: nil, live: live, worktree: "/repo") == .choose([live[1], live[0]]))
  }

  @Test func noSessionCopies() {
    #expect(DeliveryPlan.plan(tiedSession: nil, tie: nil, live: [], worktree: "/repo") == .copy(.noSession))
  }

  /// A session in a nested worktree or repository works on other changes, so it is not offered.
  @Test func sessionsInNestedRepositoriesDoNotMatch() {
    let gitFolders: Set<String> = ["/repo/.claude/worktrees/wt1", "/repo/vendor/lib"]
    let live = [
      Self.session("nested-worktree", cwd: "/repo/.claude/worktrees/wt1"),
      Self.session("nested-deeper", cwd: "/repo/vendor/lib/src"),
      Self.session("here", cwd: "/repo/Sources"),
    ]
    let plan = DeliveryPlan.plan(
      tiedSession: "nested-worktree", tie: .reader, live: live, worktree: "/repo", hasGitEntry: gitFolders.contains)
    #expect(plan == .push(live[2]))
    // The worktree's own .git does not count.
    #expect(!DeliveryPlan.isNested("/repo", below: "/repo") { $0 == "/repo" })
    #expect(!DeliveryPlan.isNested("/repo/a/b", below: "/repo/") { _ in false })
    #expect(DeliveryPlan.isNested("/repo/a/b", below: "/repo") { $0 == "/repo/a/b" })
  }

  @Test func nestedRepositoriesAreFoundOnDisk() throws {
    let root = temporaryFolder("NestedRepositories")
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    try manager.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try manager.createDirectory(at: root.appendingPathComponent("plain/deep"), withIntermediateDirectories: true)
    try manager.createDirectory(at: root.appendingPathComponent("wt/src"), withIntermediateDirectories: true)
    // A linked worktree has a .git file, and a nested clone a .git folder.
    try Data("gitdir: elsewhere\n".utf8).write(to: root.appendingPathComponent("wt/.git"))
    try manager.createDirectory(at: root.appendingPathComponent("clone/.git"), withIntermediateDirectories: true)
    let path = root.path
    #expect(!DeliveryPlan.isNested(path + "/plain/deep", below: path, hasGitEntry: DeliveryPlan.hasGitEntry))
    #expect(DeliveryPlan.isNested(path + "/wt/src", below: path, hasGitEntry: DeliveryPlan.hasGitEntry))
    #expect(DeliveryPlan.isNested(path + "/clone", below: path, hasGitEntry: DeliveryPlan.hasGitEntry))
  }

  /// If the session the user chose has gone, the user is asked again rather than Send picking one.
  @Test func aChosenSessionThatHasGoneAsksAgain() {
    let live = [Self.session("other")]
    #expect(DeliveryPlan.plan(tiedSession: "gone", tie: .user, live: live, worktree: "/repo") == .choose(live))
    #expect(DeliveryPlan.plan(tiedSession: "gone", tie: .launch, live: live, worktree: "/repo") == .push(live[0]))
  }

  @Test func theUsersChoiceToCopyIsKept() {
    #expect(DeliveryPlan.plan(tiedSession: nil, tie: .user, live: [Self.session("a")], worktree: "/repo")
      == .copy(.userChoseCopy))
  }

  @Test func insideMeansTheFolderOrBelowIt() {
    #expect(DeliveryPlan.isInside("/repo", "/repo"))
    #expect(DeliveryPlan.isInside("/repo/a/b", "/repo"))
    #expect(DeliveryPlan.isInside("/repo/a", "/repo/"))
    #expect(!DeliveryPlan.isInside("/repo2", "/repo"))
    #expect(!DeliveryPlan.isInside("/", "/repo"))
  }

  @Test func aPushNeedsATestedVersionAndASocket() {
    var session = LiveSession(id: "a", pid: 1, cwd: "/repo", socketPath: "/tmp/a.sock", version: AgentVersion([2, 1, 326]))
    let known = AgentSession(id: "a", socketPath: "/tmp/known.sock", seenAt: Date())
    func route(_ session: LiveSession, installed: AgentVersion? = nil, untested: Bool = false, root: String? = nil)
      -> Result<PushRoute, CopyReason>
    {
      DeliveryPlan.route(
        for: session, known: known, installedVersion: installed, allowsUntestedVersions: untested, pushRoot: root)
    }
    #expect(route(session) == .success(.inbox(socketPath: "/tmp/a.sock", pid: 1)))

    session.version = AgentVersion([2, 1, 400])
    #expect(route(session) == .failure(.untestedVersion(.claudeCode, AgentVersion([2, 1, 400]))))
    #expect(route(session, untested: true) == .success(.inbox(socketPath: "/tmp/a.sock", pid: 1)))

    // Without a registry entry, the installed version and the socket the session reported are used.
    session.version = nil
    session.socketPath = nil
    #expect(route(session) == .failure(.unknownVersion(.claudeCode)))
    #expect(route(session, installed: AgentVersion([2, 1, 325])) == .success(.inbox(socketPath: "/tmp/known.sock", pid: 1)))
    #expect(
      DeliveryPlan.route(
        for: session, known: nil, installedVersion: AgentVersion([2, 1, 325]), allowsUntestedVersions: false,
        pushRoot: nil) == .failure(.noSocket))
  }

  /// Codex takes the prompt on its queue, by thread id, under the home that holds the session's file.
  @Test func aCodexPushGoesOnItsQueue() {
    var session = LiveSession(agent: .codex, id: "t1", pid: 7, cwd: "/repo", version: AgentVersion([0, 174, 0]))
    func route(_ session: LiveSession, installed: AgentVersion? = nil, untested: Bool = false)
      -> Result<PushRoute, CopyReason>
    {
      DeliveryPlan.route(
        for: session, known: AgentSession(id: "t1", configDirectory: "/reported", seenAt: Date(), agent: .codex),
        installedVersion: installed, allowsUntestedVersions: untested, pushRoot: nil)
    }
    #expect(route(session) == .success(.codexQueue(thread: "t1", codexHome: nil)))
    session.configDirectory = "/work/codex-home"
    #expect(route(session) == .success(.codexQueue(thread: "t1", codexHome: "/work/codex-home")))

    // Each agent has its own tested versions, and the same setting allows untested ones.
    session.version = AgentVersion([2, 1, 326])
    #expect(route(session) == .failure(.untestedVersion(.codex, AgentVersion([2, 1, 326]))))
    #expect(route(session, untested: true) == .success(.codexQueue(thread: "t1", codexHome: "/work/codex-home")))
    session.version = nil
    #expect(route(session) == .failure(.unknownVersion(.codex)))
    #expect(route(session, installed: AgentVersion([0, 174, 0])) == .success(.codexQueue(thread: "t1", codexHome: "/work/codex-home")))
  }

  /// Claude Code and Codex sessions are matched by directory together, the most recently active first.
  @Test func bothAgentsAreCandidates() {
    let live = [
      LiveSession(id: "claude", pid: 1, cwd: "/repo", updatedAt: Date(timeIntervalSince1970: 1)),
      LiveSession(agent: .codex, id: "codex", pid: 2, cwd: "/repo/src", updatedAt: Date(timeIntervalSince1970: 2)),
      LiveSession(agent: .codex, id: "elsewhere", pid: 3, cwd: "/other"),
    ]
    #expect(DeliveryPlan.plan(tiedSession: nil, tie: nil, live: live, worktree: "/repo", hasGitEntry: { _ in false })
      == .choose([live[1], live[0]]))
    #expect(DeliveryPlan.plan(tiedSession: "codex", tie: .launch, live: live, worktree: "/repo", hasGitEntry: { _ in false })
      == .push(live[1]))
  }

  /// In development, DIFFRACTION_PUSH_ROOT keeps pushes inside a throwaway folder.
  @Test func thePushRootRefusesSessionsOutsideIt() {
    let session = LiveSession(id: "a", pid: 1, cwd: "/Users/me/real", socketPath: "/tmp/a.sock", version: AgentVersion([2, 1, 326]))
    let result = DeliveryPlan.route(
      for: session, known: nil, installedVersion: nil, allowsUntestedVersions: true, pushRoot: "/Users/me/throwaway")
    #expect(result == .failure(.outsidePushRoot("/Users/me/real")))
    let codex = LiveSession(agent: .codex, id: "t", pid: 1, cwd: "/Users/me/real", version: AgentVersion([0, 174, 0]))
    #expect(
      DeliveryPlan.route(
        for: codex, known: nil, installedVersion: nil, allowsUntestedVersions: true, pushRoot: "/Users/me/throwaway")
        == .failure(.outsidePushRoot("/Users/me/real")))
  }

  @Test func reasonsNameTheAgent() {
    #expect(CopyReason.noSession.explanation == "No agent session is working in this worktree.")
    #expect(
      CopyReason.untestedVersion(.codex, AgentVersion([0, 175, 0])).explanation
        == "Codex 0.175.0 is outside the versions Diffraction has tested for live push (0.174.0).")
    #expect(CopyReason.unknownVersion(.codex).explanation == "The session's Codex version is unknown.")
  }
}

@Suite struct InboxSocketTests {
  @Test func theMessageIsOneJSONLine() throws {
    let line = InboxSocket.line(for: "Line one\nLine \"two\"")
    #expect(line.last == 0x0A)
    #expect(line.dropLast().contains(0x0A) == false)
    let object = try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
    #expect(object["type"] as? String == "user")
    let message = try #require(object["message"] as? [String: Any])
    #expect(message["role"] as? String == "user")
    #expect(message["content"] as? String == "Line one\nLine \"two\"")
  }

  /// A socket the test owns, in its own folder, receives exactly the line.
  @Test func pushWritesTheLineAndCloses() async throws {
    let listener = try TestListener()
    defer { listener.close() }
    let received = Task.detached { listener.acceptAndReadAll() }
    // The test listens in its own process, so its pid is the listener's.
    try InboxSocket.push("Review r1 has 1 open comment.", to: listener.path, listenerPID: getpid())
    #expect(await received.value == InboxSocket.line(for: "Review r1 has 1 open comment."))
  }

  /// A socket that another process listens on, such as a recorded path a new session reuses, gets nothing.
  @Test func aSocketAnotherProcessListensOnIsRefused() async throws {
    let listener = try TestListener()
    defer { listener.close() }
    let received = Task.detached { listener.acceptAndReadAll() }
    let other = getpid() + 1
    #expect(throws: InboxError.wrongListener(expected: other, found: getpid())) {
      try InboxSocket.push("hi", to: listener.path, listenerPID: other)
    }
    #expect(await received.value.isEmpty)
  }

  @Test func onlyASocketIsWrittenTo() throws {
    let folder = try TestListener.shortFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let file = folder + "/plain"
    try Data("x".utf8).write(to: URL(fileURLWithPath: file))
    #expect(throws: InboxError.notASocket(file)) { try InboxSocket.push("hi", to: file, listenerPID: getpid()) }
    #expect(throws: InboxError.failed("stat", errno: ENOENT)) { try InboxSocket.push("hi", to: folder + "/missing", listenerPID: getpid()) }
    #expect(throws: InboxError.pathTooLong("relative")) { try InboxSocket.push("hi", to: "relative", listenerPID: getpid()) }
  }

  /// A socket left behind by a session that ended refuses the connection.
  @Test func aSocketNoOneListensOnFails() throws {
    let listener = try TestListener()
    listener.close(keepingFile: true)
    defer { try? FileManager.default.removeItem(atPath: listener.folder) }
    #expect(throws: InboxError.failed("connect", errno: ECONNREFUSED)) { try InboxSocket.push("hi", to: listener.path, listenerPID: getpid()) }
  }
}

/// A Unix socket a test listens on, in a short folder of its own, since socket paths are limited to 104 bytes.
final class TestListener: @unchecked Sendable {
  let folder: String
  let path: String
  private var fd: Int32

  static func shortFolder() throws -> String {
    var template = Array("/tmp/dfx-XXXXXX".utf8CString)
    guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
    return String(cString: made)
  }

  init() throws {
    folder = try Self.shortFolder()
    path = folder + "/inbox.sock"
    fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: bytes)
      buffer[bytes.count] = 0
    }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(fd, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
  }

  /// Accepts one connection and reads until the writer closes.
  func acceptAndReadAll() -> Data {
    let connection = accept(fd, nil, nil)
    guard connection >= 0 else { return Data() }
    defer { Darwin.close(connection) }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = read(connection, &buffer, buffer.count)
      if count <= 0 { break }
      data.append(contentsOf: buffer[0..<count])
    }
    return data
  }

  func close(keepingFile: Bool = false) {
    Darwin.close(fd)
    fd = -1
    if !keepingFile { try? FileManager.default.removeItem(atPath: folder) }
  }
}

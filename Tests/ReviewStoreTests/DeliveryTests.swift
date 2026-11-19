import Darwin
import Foundation
import Testing

@testable import ReviewStore

/// Reading Claude Code's sessions, choosing where a send goes, and writing to an inbox socket. Every session
/// and socket here is fake: tests never list or message a real Claude Code session.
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
    var session = ClaudeSession(id: "aaaa-1", pid: 101, cwd: "/repo")
    let registry = #"{"pid": 101, "sessionId": "aaaa-1", "version": "2.1.326", "messagingSocketPath": "/tmp/cc-socks/101.sock", "updatedAt": 1794874482192}"#
    ClaudeSessions.addRegistry(Data(registry.utf8), to: &session)
    #expect(session.socketPath == "/tmp/cc-socks/101.sock")
    #expect(session.version == ClaudeVersion([2, 1, 326]))
    #expect(session.updatedAt == Date(timeIntervalSince1970: 1_794_874_482.192))
  }

  /// Process ids are reused, so a registry file for another session is ignored.
  @Test func aRegistryForAnotherSessionIsIgnored() {
    var session = ClaudeSession(id: "aaaa-1", pid: 101, cwd: "/repo")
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
    #expect(ClaudeVersion("2.1.326 (Claude Code)") == ClaudeVersion([2, 1, 326]))
    #expect(ClaudeVersion("2.1.99")! < ClaudeVersion("2.1.326")!)
    #expect(ClaudeVersion("2.1") == ClaudeVersion([2, 1]))
    #expect(ClaudeVersion("2.1")! < ClaudeVersion("2.1.1")!)
    #expect(ClaudeVersion("two") == nil)
    #expect(ClaudeVersion("2..1") == nil)
    #expect(ClaudeVersion.tested.contains(ClaudeVersion([2, 1, 325])))
    #expect(ClaudeVersion.tested.contains(ClaudeVersion([2, 1, 326])))
    #expect(ClaudeVersion.tested.contains(ClaudeVersion([2, 1, 327])))
    #expect(!ClaudeVersion.tested.contains(ClaudeVersion([2, 1, 328])))
    #expect(!ClaudeVersion.tested.contains(ClaudeVersion([2, 1, 324])))
  }
}

@Suite struct DeliveryPlanTests {
  static func session(_ id: String, cwd: String = "/repo", active: TimeInterval = 0) -> ClaudeSession {
    ClaudeSession(id: id, pid: 1, cwd: cwd, updatedAt: Date(timeIntervalSince1970: active))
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
    var session = ClaudeSession(id: "a", pid: 1, cwd: "/repo", socketPath: "/tmp/a.sock", version: ClaudeVersion([2, 1, 326]))
    let known = AgentSession(id: "a", socketPath: "/tmp/known.sock", seenAt: Date())
    func socket(_ session: ClaudeSession, installed: ClaudeVersion? = nil, untested: Bool = false, root: String? = nil)
      -> Result<String, CopyReason>
    {
      DeliveryPlan.socket(
        for: session, known: known, installedVersion: installed, allowsUntestedVersions: untested, pushRoot: root)
    }
    #expect(socket(session) == .success("/tmp/a.sock"))

    session.version = ClaudeVersion([2, 1, 400])
    #expect(socket(session) == .failure(.untestedVersion(ClaudeVersion([2, 1, 400]))))
    #expect(socket(session, untested: true) == .success("/tmp/a.sock"))

    // Without a registry entry, the installed version and the socket the session reported are used.
    session.version = nil
    session.socketPath = nil
    #expect(socket(session) == .failure(.unknownVersion))
    #expect(socket(session, installed: ClaudeVersion([2, 1, 325])) == .success("/tmp/known.sock"))
    #expect(
      DeliveryPlan.socket(
        for: session, known: nil, installedVersion: ClaudeVersion([2, 1, 325]), allowsUntestedVersions: false,
        pushRoot: nil) == .failure(.noSocket))
  }

  /// In development, DIFFRACTION_PUSH_ROOT keeps pushes inside a throwaway folder.
  @Test func thePushRootRefusesSessionsOutsideIt() {
    let session = ClaudeSession(id: "a", pid: 1, cwd: "/Users/me/real", socketPath: "/tmp/a.sock", version: ClaudeVersion([2, 1, 326]))
    let result = DeliveryPlan.socket(
      for: session, known: nil, installedVersion: nil, allowsUntestedVersions: true, pushRoot: "/Users/me/throwaway")
    #expect(result == .failure(.outsidePushRoot("/Users/me/real")))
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

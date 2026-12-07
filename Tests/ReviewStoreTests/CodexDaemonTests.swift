import Darwin
import Foundation
import Testing

@testable import ReviewStore

/// Codex sessions on the background server, read from a fake server on a temporary socket. No test connects to
/// a real Codex server.
@Suite(.timeLimit(.minutes(1)))
struct CodexDaemonTests {
  /// A thread as `thread/read` returns it from Codex 0.174.0, shortened.
  static func thread(
    _ id: String = "01a24d60-eeb1-7a60-a81a-147eebae62be", cwd: String = "/repo", originator: String = "codex-tui",
    status: [String: Any] = ["type": "idle"], extra: [String: Any] = [:]
  ) -> [String: Any] {
    [
      "id": id, "cwd": cwd, "name": "Resolve review", "cliVersion": "0.170.0", "source": "vscode",
      "originator": originator, "parentThreadId": NSNull(), "ephemeral": false, "status": status,
      "createdAt": 1_796_594_527, "updatedAt": 1_796_594_756,
    ].merging(extra) { $1 }
  }

  @Test func aTUIThreadBecomesASession() throws {
    let session = try #require(
      CodexDaemon.session(Self.thread(), pid: 9991, serverVersion: AgentVersion([0, 174, 0]), configDirectory: nil))
    #expect(session.agent == .codex)
    #expect(session.id == "01a24d60-eeb1-7a60-a81a-147eebae62be")
    #expect(session.pid == 9991)
    #expect(session.cwd == "/repo")
    #expect(session.name == "Resolve review")
    #expect(session.status == "idle")
    // The server's version counts, not the one that created the thread.
    #expect(session.version == AgentVersion([0, 174, 0]))
    #expect(session.startedAt == Date(timeIntervalSince1970: 1_796_594_527))
    #expect(session.updatedAt == Date(timeIntervalSince1970: 1_796_594_756))
    #expect(session.socketPath == nil)
    #expect(
      CodexDaemon.session(Self.thread(), pid: 1, serverVersion: nil, configDirectory: "/work/codex")?.version
        == AgentVersion([0, 170, 0]))
  }

  /// An approval the thread waits on is reported as Claude Code reports a permission prompt.
  @Test func theServersStatusIsKept() {
    func session(_ status: [String: Any]) -> LiveSession? {
      CodexDaemon.session(Self.thread(status: status), pid: 1, serverVersion: nil, configDirectory: nil)
    }
    #expect(session(["type": "active", "activeFlags": [String]()])?.status == "busy")
    let approval = session(["type": "active", "activeFlags": ["waitingOnApproval"]])
    #expect(approval?.isWaitingOnPermission == true)
    let question = session(["type": "active", "activeFlags": ["waitingOnUserInput"]])
    #expect(question?.status == "waiting")
    #expect(question?.isWaitingOnPermission == false)
    #expect(session(["type": "notLoaded"]) == nil)
    #expect(session(["type": "systemError"]) == nil)
  }

  /// Only top-level threads the TUI started are offered.
  @Test func otherThreadsAreNotOffered() {
    func offered(_ thread: [String: Any]) -> Bool {
      CodexDaemon.session(thread, pid: 1, serverVersion: nil, configDirectory: nil) != nil
    }
    #expect(offered(Self.thread()))
    #expect(!offered(Self.thread(originator: "codex_desktop")))
    #expect(!offered(Self.thread(originator: "codex_exec")))
    #expect(!offered(Self.thread(extra: ["parentThreadId": "01a24d60-0000"])))
    #expect(!offered(Self.thread(extra: ["source": ["subAgent": ["other": "x"]]])))
    #expect(!offered(Self.thread(extra: ["ephemeral": true])))
    #expect(!offered(Self.thread(cwd: "relative")))
    #expect(!offered(Self.thread("bad id")))
  }

  @Test func theServersVersionComesFromItsUserAgent() {
    #expect(CodexDaemon.serverVersion("codex-tui/0.174.0 (Mac OS 27.0.1; arm64) herdr/0.9.5 (diffraction; 1)") == AgentVersion([0, 174, 0]))
    #expect(CodexDaemon.serverVersion("codex-tui") == nil)
  }

  @Test func framesRoundTrip() {
    let payload = Array(String(repeating: "x", count: 70_000).utf8)
    let encoded = WebSocketFrame.encode(opcode: 1, payload: payload, mask: [1, 2, 3, 4])
    #expect(WebSocketFrame.decode(encoded) == .frame(WebSocketFrame(isFinal: true, opcode: 1, payload: payload), length: encoded.count))
    #expect(WebSocketFrame.decode(Array(encoded.prefix(100))) == .needMore)
    let short = WebSocketFrame.encode(opcode: 9, payload: [7], mask: [0, 0, 0, 0])
    #expect(short == [0x89, 0x81, 0, 0, 0, 0, 7])
    // A server's frames are not masked.
    #expect(WebSocketFrame.decode([0x01, 0x02, 0x61, 0x62]) == .frame(WebSocketFrame(isFinal: false, opcode: 1, payload: [0x61, 0x62]), length: 4))
  }

  @Test func listsTheThreadsAFakeServerHosts() throws {
    let server = try FakeServer { method, params in
      switch method {
      case "initialize": ["userAgent": "codex-tui/0.174.0 (Mac OS 27.0.1; arm64)", "codexHome": "/x"]
      case "thread/loaded/list" where params["cursor"] == nil: ["data": ["t1", "sub"], "nextCursor": "next"]
      case "thread/loaded/list": ["data": ["gone"], "nextCursor": NSNull()]
      case "thread/read" where params["threadId"] as? String == "t1": ["thread": Self.thread("t1")]
      case "thread/read" where params["threadId"] as? String == "sub":
        ["thread": Self.thread("sub", extra: ["parentThreadId": "t1"])]
      default: nil
      }
    }
    defer { server.stop() }
    let sessions = try CodexDaemon.sessions(home: server.home, defaultHome: "/elsewhere")
    #expect(sessions.map(\.id) == ["t1"])
    #expect(sessions.first?.pid == getpid())
    #expect(sessions.first?.version == AgentVersion([0, 174, 0]))
    #expect(sessions.first?.configDirectory == server.home)
    #expect(server.methods == ["initialize", "initialized", "thread/loaded/list", "thread/loaded/list", "thread/read", "thread/read", "thread/read"])
  }

  /// A missing or silent server means no sessions, soon.
  @Test func noServerMeansNoSessions() throws {
    #expect(try CodexDaemon.sessions(home: "/nonexistent-codex-home", defaultHome: "/x").isEmpty)
    let silent = try FakeServer(silentFor: ["initialize"]) { _, _ in nil }
    defer { silent.stop() }
    let start = ContinuousClock.now
    #expect(try CodexDaemon.sessions(home: silent.home, defaultHome: "/x", timeout: .milliseconds(300)).isEmpty)
    #expect(ContinuousClock.now - start < .seconds(2))
  }

  /// A server that stops answering after listing its threads fails the listing, since the threads it did not
  /// describe, such as the tied session, would otherwise look gone.
  @Test func aServerThatStopsAnsweringFails() throws {
    let server = try FakeServer(silentFor: ["thread/read"]) { method, _ in
      switch method {
      case "initialize": ["userAgent": "codex-tui/0.174.0"]
      case "thread/loaded/list": ["data": ["t1"], "nextCursor": NSNull()]
      default: nil
      }
    }
    defer { server.stop() }
    #expect(throws: CodexDaemon.Failure.timedOut) {
      try CodexDaemon.sessions(home: server.home, defaultHome: "/x", timeout: .milliseconds(300))
    }
  }

  /// A thread on the server is listed once, with the server's status.
  @Test func serverSessionsComeFirstAndOnce() {
    let hosted = LiveSession(agent: .codex, id: "t1", pid: 1, cwd: "/repo", status: "busy")
    let inProcess = [
      LiveSession(agent: .codex, id: "t1", pid: 2, cwd: "/repo"), LiveSession(agent: .codex, id: "t2", pid: 3, cwd: "/repo"),
    ]
    let merged = AgentSessionsClient.merged(hosted: [hosted], inProcess: inProcess)
    #expect(merged.map(\.id) == ["t1", "t2"])
    #expect(merged[0].status == "busy")
  }
}

/// A Codex background server stand-in: a Unix socket in a temporary Codex home that upgrades to a WebSocket
/// and answers each JSON-RPC request with `answer`, or with an error when it returns nil. It never answers
/// the methods in `silentFor`.
final class FakeServer: @unchecked Sendable {
  let home: String
  private let socketPath: String
  private let listener: Int32
  private let lock = NSLock()
  private var received: [String] = []
  private var connection: Int32 = -1

  var methods: [String] { lock.withLock { received } }

  init(silentFor: Set<String> = [], answer: @escaping @Sendable (String, [String: Any]) -> [String: Any]?) throws {
    let folder = temporaryFolder("CodexDaemonTests")
    home = folder.path
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("app-server-control"), withIntermediateDirectories: true)
    // The real socket lives in a short temporary path, and the home links to it, as Codex's does.
    socketPath = NSTemporaryDirectory() + "cd-\(UUID().uuidString.prefix(8)).sock"
    try FileManager.default.createSymbolicLink(
      atPath: CodexDaemon.socketPath(home: home), withDestinationPath: socketPath)
    listener = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: bytes)
      buffer[bytes.count] = 0
    }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(listener, 4) == 0 else { throw CocoaError(.fileWriteUnknown) }
    let listener = listener
    Thread { [self] in serve(listener, silentFor: silentFor, answer) }.start()
  }

  func stop() {
    lock.withLock {
      if connection >= 0 { shutdown(connection, SHUT_RDWR) }
    }
    shutdown(listener, SHUT_RDWR)
    close(listener)
    unlink(socketPath)
    try? FileManager.default.removeItem(atPath: home)
  }

  private func serve(_ listener: Int32, silentFor: Set<String>, _ answer: (String, [String: Any]) -> [String: Any]?) {
    let fd = accept(listener, nil, nil)
    guard fd >= 0 else { return }
    lock.withLock { connection = fd }
    defer { close(fd) }
    var buffer: [UInt8] = []
    func fill() -> Bool {
      var chunk = [UInt8](repeating: 0, count: 65536)
      let count = read(fd, &chunk, chunk.count)
      guard count > 0 else { return false }
      buffer += chunk[..<count]
      return true
    }
    while !String(decoding: buffer, as: UTF8.self).contains("\r\n\r\n") { guard fill() else { return } }
    buffer.removeAll()
    send(fd, Array("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".utf8))
    while true {
      guard case let .frame(frame, length) = WebSocketFrame.decode(buffer) else {
        guard fill() else { return }
        continue
      }
      buffer.removeFirst(length)
      guard let message = (try? JSONSerialization.jsonObject(with: Data(frame.payload))) as? [String: Any],
        let method = message["method"] as? String
      else { continue }
      lock.withLock { received.append(method) }
      guard let id = message["id"], !silentFor.contains(method) else { continue }
      // A notification first, which the client skips.
      reply(fd, ["method": "remoteControl/status/changed", "params": [:]])
      if let result = answer(method, message["params"] as? [String: Any] ?? [:]) {
        reply(fd, ["id": id, "result": result])
      } else {
        reply(fd, ["id": id, "error": ["code": -32600, "message": "thread not loaded"]])
      }
    }
  }

  private func reply(_ fd: Int32, _ object: [String: Any]) {
    let payload = Array(try! JSONSerialization.data(withJSONObject: object))
    var frame: [UInt8] = [0x81]
    if payload.count < 126 {
      frame.append(UInt8(payload.count))
    } else {
      frame += [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
    }
    send(fd, frame + payload)
  }

  private func send(_ fd: Int32, _ bytes: [UInt8]) {
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
  }
}

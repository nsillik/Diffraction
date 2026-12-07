import Darwin
import Foundation

/// Finds Codex TUI sessions that run on Codex's shared background server (see docs/agentic-features.md,
/// "Codex sessions").
///
/// A plain `codex` starts its thread on the background server, `codex app-server --managed-daemon`, which then
/// holds the session file, so the TUI's own process holds none. The server answers JSON-RPC over a WebSocket on
/// the Unix socket `$CODEX_HOME/app-server-control/app-server-control.sock`. `thread/loaded/list` gives the
/// threads it hosts, and `thread/read` describes each one, with its live status.
///
/// None of this is a public contract, so every failure means "no sessions on the server": a missing,
/// foreign, or silent server never hides the sessions found otherwise.
public enum CodexDaemon {
  /// The control socket of a Codex home.
  public static func socketPath(home: String) -> String {
    (home as NSString).appendingPathComponent("app-server-control/app-server-control.sock")
  }

  /// The TUI sessions the background server of `home` hosts. A home other than `defaultHome` is recorded as the
  /// sessions' configuration folder, so a push uses the same one.
  ///
  /// No server, or one that does not connect and answer `initialize` within `timeout`, means no sessions. Once
  /// it has answered, each request has `timeout` of its own, and a server that stops answering or closes
  /// partway throws, since the list would look complete without the threads it did not describe. A thread
  /// that unloads between the list and its read is left out.
  public static func sessions(
    home: String, defaultHome: String, timeout: Duration = .seconds(2)
  ) throws(Failure) -> [LiveSession] {
    guard let connection = try? Connection(path: socketPath(home: home), deadline: ContinuousClock.now + timeout)
    else { return [] }
    defer { connection.close() }
    let server: [String: Any]
    do {
      server = try connection.request(
        "initialize", params: ["clientInfo": ["name": "diffraction", "title": "Diffraction", "version": "1"]])
      try connection.notify("initialized")
    } catch {
      return []
    }
    let version = (server["userAgent"] as? String).flatMap(serverVersion)
    var ids: [String] = []
    var cursor: String?
    // A page limit keeps a misbehaving server from looping forever.
    for _ in 0..<20 {
      var params: [String: Any] = [:]
      if let cursor { params["cursor"] = cursor }
      connection.deadline = ContinuousClock.now + timeout
      let page: [String: Any]
      do {
        page = try connection.request("thread/loaded/list", params: params)
      } catch .rpcError {
        // A server that cannot list its threads has none to offer.
        return []
      }
      ids += (page["data"] as? [String]) ?? []
      cursor = page["nextCursor"] as? String
      if cursor == nil { break }
    }
    let configDirectory = home == defaultHome ? nil : home
    var sessions: [LiveSession] = []
    for id in ids {
      connection.deadline = ContinuousClock.now + timeout
      let read: [String: Any]
      do {
        read = try connection.request("thread/read", params: ["threadId": id])
      } catch .rpcError {
        continue
      }
      guard let thread = read["thread"] as? [String: Any],
        let session = session(thread, pid: connection.peerPID, serverVersion: version, configDirectory: configDirectory)
      else { continue }
      sessions.append(session)
    }
    return sessions
  }

  /// A live session for a thread `thread/read` describes, or nil if Diffraction does not offer it.
  ///
  /// Only top-level threads that the TUI started are offered: their `originator` is `codex-tui`. The desktop
  /// app's, the IDE extension's, and `codex exec`'s threads have other originators, and subagents have a parent
  /// thread. A thread that is not loaded or has failed is skipped. An approval or a question the thread waits
  /// on is reported as Claude Code reports a permission prompt.
  static func session(
    _ thread: [String: Any], pid: Int32, serverVersion: AgentVersion?, configDirectory: String?
  ) -> LiveSession? {
    guard let id = thread["id"] as? String, SessionEnvironment.isPlausibleID(id),
      let cwd = thread["cwd"] as? String, SessionEnvironment.isPlausiblePath(cwd),
      thread["originator"] as? String == "codex-tui", thread["source"] is String,
      thread["parentThreadId"] as? String == nil, thread["ephemeral"] as? Bool != true,
      let status = thread["status"] as? [String: Any]
    else { return nil }
    let state: String
    var waitingFor: String?
    switch status["type"] as? String {
    case "idle": state = "idle"
    case "active":
      let flags = status["activeFlags"] as? [String] ?? []
      if flags.contains("waitingOnApproval") {
        state = "waiting"
        waitingFor = "permission prompt"
      } else if flags.contains("waitingOnUserInput") {
        state = "waiting"
        waitingFor = "user input"
      } else {
        state = "busy"
      }
    default: return nil
    }
    let name = (thread["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return LiveSession(
      agent: .codex, id: id, pid: pid, cwd: cwd, name: name?.isEmpty == false ? name : nil, status: state,
      waitingFor: waitingFor, startedAt: seconds(thread["createdAt"]),
      // The server runs the session, so its version counts, not the one that created the thread.
      version: serverVersion ?? (thread["cliVersion"] as? String).flatMap(AgentVersion.init),
      updatedAt: seconds(thread["updatedAt"]), configDirectory: configDirectory)
  }

  /// The version in the server's user agent, such as `codex-tui/0.174.0 (Mac OS 27.0.1; arm64)`.
  static func serverVersion(_ userAgent: String) -> AgentVersion? {
    guard let product = userAgent.split(separator: " ").first, let slash = product.firstIndex(of: "/") else { return nil }
    return AgentVersion(String(product[product.index(after: slash)...]))
  }

  private static func seconds(_ value: Any?) -> Date? {
    (value as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
  }

  public enum Failure: Error, Equatable {
    case unsafeSocket
    case unreachable
    case timedOut
    case closed
    case protocolError
    case rpcError(String)
  }

  /// One WebSocket connection to the server, with JSON-RPC requests over it. Every read and write gives up at
  /// the deadline.
  final class Connection {
    let fd: Int32
    /// The server's process.
    let peerPID: Int32
    /// When the current request gives up.
    var deadline: ContinuousClock.Instant
    private var buffer: [UInt8] = []
    private var nextID = 1

    /// Connects to a socket this user owns, whose server runs as this user, and upgrades it to a WebSocket.
    init(path: String, deadline: ContinuousClock.Instant) throws(Failure) {
      self.deadline = deadline
      // The control socket is usually a link to a socket in a private temporary folder.
      var link = stat()
      guard lstat(path, &link) == 0, link.st_uid == getuid() else { throw .unreachable }
      guard let resolved = realpath(path, nil) else { throw .unreachable }
      let target = String(cString: resolved)
      free(resolved)
      var info = stat()
      guard stat(target, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid(),
        SessionEnvironment.isPlausibleSocketPath(target)
      else { throw .unsafeSocket }

      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw .unreachable }
      var on: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
      // Non-blocking, so a server with a full backlog cannot hold the connect.
      _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(target.utf8)
      withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: bytes)
        buffer[bytes.count] = 0
      }
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      if connected != 0 {
        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var failure: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        let left = deadline - ContinuousClock.now
        let milliseconds = Int32(clamping: max(1, left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000))
        guard errno == EINPROGRESS, left > .zero, poll(&poller, 1, milliseconds) == 1,
          getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &size) == 0, failure == 0
        else {
          Darwin.close(fd)
          throw .unreachable
        }
      }
      var uid: uid_t = 0
      var gid: gid_t = 0
      var peer: pid_t = 0
      var length = socklen_t(MemoryLayout<pid_t>.size)
      guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0
      else {
        Darwin.close(fd)
        throw .unsafeSocket
      }
      self.fd = fd
      self.peerPID = peer
      do {
        try upgrade()
      } catch {
        Darwin.close(fd)
        throw error
      }
    }

    func close() {
      Darwin.close(fd)
    }

    /// Sends a request and waits for its result, skipping the notifications the server sends meanwhile.
    func request(_ method: String, params: [String: Any]) throws(Failure) -> [String: Any] {
      let id = nextID
      nextID += 1
      try sendText(try Self.json(["id": id, "method": method, "params": params]))
      while true {
        let text = try receiveText()
        guard let message = (try? JSONSerialization.jsonObject(with: Data(text))) as? [String: Any]
        else { throw .protocolError }
        guard message["method"] == nil, (message["id"] as? NSNumber)?.intValue == id else { continue }
        if let error = message["error"] as? [String: Any] { throw .rpcError(error["message"] as? String ?? "error") }
        guard let result = message["result"] as? [String: Any] else { throw .protocolError }
        return result
      }
    }

    func notify(_ method: String) throws(Failure) {
      try sendText(try Self.json(["method": method]))
    }

    private static func json(_ object: [String: Any]) throws(Failure) -> [UInt8] {
      guard let data = try? JSONSerialization.data(withJSONObject: object) else { throw .protocolError }
      return Array(data)
    }

    private func upgrade() throws(Failure) {
      var key = [UInt8](repeating: 0, count: 16)
      arc4random_buf(&key, key.count)
      let request =
        "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: \(Data(key).base64EncodedString())\r\nSec-WebSocket-Version: 13\r\n\r\n"
      try write(Array(request.utf8))
      let end: [UInt8] = Array("\r\n\r\n".utf8)
      while true {
        if let range = Self.firstRange(of: end, in: buffer) {
          let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
          buffer.removeSubrange(..<range.upperBound)
          guard head.hasPrefix("HTTP/1.1 101") else { throw .protocolError }
          return
        }
        guard buffer.count < 16384 else { throw .protocolError }
        try fill()
      }
    }

    private static func firstRange(of needle: [UInt8], in haystack: [UInt8]) -> Range<Int>? {
      guard haystack.count >= needle.count else { return nil }
      for start in 0...(haystack.count - needle.count) where Array(haystack[start..<(start + needle.count)]) == needle {
        return start..<(start + needle.count)
      }
      return nil
    }

    private func sendText(_ payload: [UInt8]) throws(Failure) {
      try write(WebSocketFrame.encode(opcode: 0x1, payload: payload))
    }

    /// The next text message, after answering pings.
    private func receiveText() throws(Failure) -> [UInt8] {
      var message: [UInt8] = []
      while true {
        let frame = try nextFrame()
        switch frame.opcode {
        case 0x8: throw .closed
        case 0x9: try write(WebSocketFrame.encode(opcode: 0xA, payload: frame.payload))
        case 0xA: continue
        case 0x1, 0x0:
          message += frame.payload
          guard message.count <= WebSocketFrame.maximumMessage else { throw .protocolError }
          if frame.isFinal { return message }
        default: throw .protocolError
        }
      }
    }

    private func nextFrame() throws(Failure) -> WebSocketFrame {
      while true {
        switch WebSocketFrame.decode(buffer) {
        case let .frame(frame, length):
          buffer.removeFirst(length)
          return frame
        case .needMore: try fill()
        case .invalid: throw .protocolError
        }
      }
    }

    private func remaining() throws(Failure) -> Int32 {
      let left = deadline - ContinuousClock.now
      guard left > .zero else { throw .timedOut }
      let milliseconds = left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000
      return Int32(clamping: max(1, milliseconds))
    }

    private func fill() throws(Failure) {
      var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let ready = poll(&poller, 1, try remaining())
      if ready < 0 && errno == EINTR { return }
      guard ready > 0 else { throw .timedOut }
      var chunk = [UInt8](repeating: 0, count: 65536)
      let count = read(fd, &chunk, chunk.count)
      if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
      guard count > 0 else { throw .closed }
      buffer += chunk[..<count]
    }

    private func write(_ bytes: [UInt8]) throws(Failure) {
      var written = 0
      while written < bytes.count {
        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&poller, 1, try remaining())
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { throw .timedOut }
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: written), bytes.count - written) }
        if count < 0 {
          if errno == EAGAIN || errno == EINTR { continue }
          throw .closed
        }
        written += count
      }
    }
  }
}

/// A WebSocket frame (RFC 6455), as far as a client talking to Codex's server needs.
struct WebSocketFrame: Equatable {
  var isFinal: Bool
  var opcode: UInt8
  var payload: [UInt8]

  /// The largest message accepted: a long thread's metadata is far smaller.
  static let maximumMessage = 16 << 20

  enum Decoded: Equatable {
    case frame(WebSocketFrame, length: Int)
    case needMore
    case invalid
  }

  /// A client frame: always final and masked, as servers require.
  static func encode(opcode: UInt8, payload: [UInt8], mask: [UInt8]? = nil) -> [UInt8] {
    var frame: [UInt8] = [0x80 | opcode]
    switch payload.count {
    case ..<126: frame.append(0x80 | UInt8(payload.count))
    case ..<65536: frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
    default:
      frame.append(0x80 | 127)
      frame += (0..<8).reversed().map { UInt8((UInt64(payload.count) >> (UInt64($0) * 8)) & 0xFF) }
    }
    let key = mask ?? (0..<4).map { _ in UInt8.random(in: 0...255) }
    frame += key
    frame += payload.enumerated().map { $0.element ^ key[$0.offset % 4] }
    return frame
  }

  /// The first frame in `bytes`, unmasked, with the bytes it takes.
  static func decode(_ bytes: [UInt8]) -> Decoded {
    guard bytes.count >= 2 else { return .needMore }
    let isFinal = bytes[0] & 0x80 != 0
    let opcode = bytes[0] & 0x0F
    let masked = bytes[1] & 0x80 != 0
    var length = Int(bytes[1] & 0x7F)
    var offset = 2
    if length == 126 {
      guard bytes.count >= 4 else { return .needMore }
      length = Int(bytes[2]) << 8 | Int(bytes[3])
      offset = 4
    } else if length == 127 {
      guard bytes.count >= 10 else { return .needMore }
      var value: UInt64 = 0
      for byte in bytes[2..<10] { value = value << 8 | UInt64(byte) }
      guard value <= UInt64(maximumMessage) else { return .invalid }
      length = Int(value)
      offset = 10
    }
    var key: [UInt8] = []
    if masked {
      guard bytes.count >= offset + 4 else { return .needMore }
      key = Array(bytes[offset..<(offset + 4)])
      offset += 4
    }
    guard bytes.count >= offset + length else { return .needMore }
    var payload = Array(bytes[offset..<(offset + length)])
    if masked { payload = payload.enumerated().map { $0.element ^ key[$0.offset % 4] } }
    return .frame(WebSocketFrame(isFinal: isFinal, opcode: opcode, payload: payload), length: offset + length)
  }
}

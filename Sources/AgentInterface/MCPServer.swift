import Darwin
import Foundation
import Synchronization

/// A tool the MCP server offers.
public struct ToolDefinition: Sendable {
  public var name: String
  public var title: String
  public var description: String
  public var inputSchema: JSON
  public var readOnly: Bool
  public var idempotent: Bool
  /// Extra tool metadata, such as Claude Code's result size limit.
  public var meta: JSON?

  public init(
    name: String, title: String, description: String, inputSchema: JSON, readOnly: Bool, idempotent: Bool,
    meta: JSON? = nil
  ) {
    self.name = name
    self.title = title
    self.description = description
    self.inputSchema = inputSchema
    self.readOnly = readOnly
    self.idempotent = idempotent
    self.meta = meta
  }

  var asJSON: JSON {
    var tool: JSON = [
      "name": .string(name),
      "title": .string(title),
      "description": .string(description),
      "inputSchema": inputSchema,
      "annotations": [
        "title": .string(title),
        "readOnlyHint": .bool(readOnly),
        "destructiveHint": false,
        "idempotentHint": .bool(idempotent),
        "openWorldHint": false,
      ],
    ]
    if let meta { tool = tool.merging(["_meta": meta]) }
    return tool
  }
}

/// What a tool call returns: markdown only, never `structuredContent`, because Claude Code shows the model
/// the structured value instead of the text when both exist (see docs/agentic-features.md).
public struct ToolResult: Sendable, Equatable {
  public var text: String
  /// A mistake the model can fix, such as an unknown id. The text names the next step.
  public var isError: Bool

  public init(text: String, isError: Bool = false) {
    self.text = text
    self.isError = isError
  }
}

/// What the client sent with the tool call being answered, for code that runs inside it.
public enum ToolCall {
  /// The call's `_meta`, or nil outside a tool call.
  @TaskLocal public static var meta: JSON?
}

/// The tools behind a server.
public protocol ToolProvider: Sendable {
  var tools: [ToolDefinition] { get }
  /// Calls a tool. The task is cancelled if the client cancels the request.
  func call(_ name: String, arguments: [String: JSON]) async -> ToolResult
}

/// A hand-rolled MCP server over newline-delimited JSON-RPC (see docs/tech-stack.md, "MCP server").
///
/// Each rule comes from the MCP library spike:
///
/// - An input line is capped at 4 MB. A longer one is answered with an error and discarded up to the next
///   newline, so a runaway client cannot exhaust memory or CPU.
/// - Writes are serialised a frame at a time and partial writes are finished, so frames never interleave.
///   SIGPIPE is ignored, and a closed output ends the server.
/// - A request is registered before the next line is read, so a cancellation right behind it is not lost.
/// - When input closes, calls in flight are answered first, for at most ``drainLimit``.
/// - `server/discover` is answered with "method not found" unless ``Configuration/modern`` is set, so Claude
///   Code falls back to `initialize`.
/// - Reads block on a thread of their own, so an idle server uses no CPU.
public final class MCPServer: Sendable {
  public struct Configuration: Sendable {
    public var name = "diffraction"
    public var version = "0"
    public var instructions = ""
    public var input: Int32 = STDIN_FILENO
    public var output: Int32 = STDOUT_FILENO
    public var maximumLineBytes = 4 * 1024 * 1024
    /// Also answer `server/discover` and protocol revision 2026-07-28's stateless requests.
    public var modern = false

    public init() {}
  }

  public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  public static let modernVersion = "2026-07-28"
  /// How long calls in flight may take to answer once input has closed.
  public static let drainLimit: Duration = .seconds(2)

  let configuration: Configuration
  let provider: any ToolProvider

  private struct State {
    var inFlight: [JSON: Task<Void, Never>] = [:]
    var cancelled: Set<JSON> = []
    var inputClosed = false
    var finished = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())
  private let writeLock = Mutex(())

  public init(configuration: Configuration, provider: any ToolProvider) {
    self.configuration = configuration
    self.provider = provider
  }

  /// Serves until input closes and calls in flight have answered, or until output closes.
  public func serve() async {
    signal(SIGPIPE, SIG_IGN)
    let thread = Thread { [self] in readLoop() }
    thread.stackSize = 1 << 20
    thread.name = "dev.diffraction.mcp.read"
    thread.start()
    await withCheckedContinuation { continuation in
      let done = state.withLock { state in
        if state.finished { return true }
        state.waiters.append(continuation)
        return false
      }
      if done { continuation.resume() }
    }
  }

  // MARK: Reading

  private func readLoop() {
    var pending: [UInt8] = []
    var discarding = false
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = buffer.withUnsafeMutableBytes { read(configuration.input, $0.baseAddress, $0.count) }
      if count < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        break
      }
      if count == 0 { break }
      var start = 0
      for index in 0..<count where buffer[index] == 0x0A {
        if discarding {
          discarding = false
        } else if pending.count + (index - start) > configuration.maximumLineBytes {
          // A whole line can arrive in one read; it is held to the same cap.
          rejectOversizedLine()
        } else {
          pending.append(contentsOf: buffer[start..<index])
          handleLine(pending)
        }
        pending.removeAll(keepingCapacity: pending.count < 64 * 1024)
        start = index + 1
      }
      if start < count, !discarding {
        pending.append(contentsOf: buffer[start..<count])
        if pending.count > configuration.maximumLineBytes {
          pending.removeAll(keepingCapacity: false)
          discarding = true
          rejectOversizedLine()
        }
      }
    }
    inputDidClose()
  }

  private func rejectOversizedLine() {
    sendError(
      id: .null, code: -32600, message: "The message is over \(configuration.maximumLineBytes) bytes and was discarded.")
  }

  private func handleLine(_ bytes: [UInt8]) {
    var slice = bytes[...]
    if slice.last == 0x0D { slice = slice.dropLast() }
    guard !slice.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) else { return }
    guard let message = try? JSONDecoder().decode(JSON.self, from: Data(slice)) else {
      sendError(id: .null, code: -32700, message: "Parse error: not valid JSON.")
      return
    }
    guard case let .object(object) = message else {
      sendError(id: .null, code: -32600, message: "Invalid request: expected a JSON object. Batches are not supported.")
      return
    }
    let id = object["id"]
    if let id, !Self.isValidID(id) {
      sendError(id: .null, code: -32600, message: "Invalid request: an id must be a string or an integer.")
      return
    }
    guard let method = object["method"]?.string else {
      // A response to a request: this server sends none.
      if id != nil, object["result"] != nil || object["error"] != nil { return }
      sendError(id: id ?? .null, code: -32600, message: "Invalid request: no method.")
      return
    }
    let params = object["params"]
    guard let id else {
      handleNotification(method, params)
      return
    }
    // The request is registered before the next line is read, so a cancellation right behind it finds it.
    // The task starts inside the lock, so its own cleanup cannot run before it is recorded.
    let duplicate = state.withLock { state -> Bool in
      guard state.inFlight[id] == nil else { return true }
      state.inFlight[id] = Task.detached { [self] in
        await handleRequest(id: id, method: method, params: params)
        finishRequest(id)
      }
      return false
    }
    if duplicate {
      sendError(id: id, code: -32600, message: "Invalid request: id \(id.prettyString()) is already in flight.")
    }
  }

  static func isValidID(_ id: JSON) -> Bool {
    switch id {
    case .string, .int: true
    default: false
    }
  }

  private func handleNotification(_ method: String, _ params: JSON?) {
    guard method == "notifications/cancelled", let requestID = params?["requestId"] else { return }
    let task = state.withLock { state -> Task<Void, Never>? in
      guard let task = state.inFlight[requestID] else { return nil }
      state.cancelled.insert(requestID)
      return task
    }
    task?.cancel()
  }

  // MARK: Requests

  private func handleRequest(id: JSON, method: String, params: JSON?) async {
    let requested = params?["_meta"]?["io.modelcontextprotocol/protocolVersion"]?.string
    let isModern = configuration.modern && requested != nil && method != "initialize"
    if isModern, let requested, requested != Self.modernVersion {
      sendError(
        id: id, code: -32022, message: "Unsupported protocol version.",
        data: ["supported": .array(([Self.modernVersion] + Self.legacyVersions).map(JSON.string)), "requested": .string(requested)])
      return
    }
    var result: JSON
    switch method {
    case "initialize":
      result = initialize(params)
    case "server/discover" where configuration.modern:
      result = [
        "supportedVersions": .array(([Self.modernVersion] + Self.legacyVersions).map(JSON.string)),
        "capabilities": ["tools": [:]],
        "instructions": .string(configuration.instructions),
        "ttlMs": 3_600_000, "cacheScope": "private",
      ]
    case "ping":
      result = [:]
    case "tools/list":
      result = ["tools": .array(provider.tools.map(\.asJSON))]
      if isModern { result = result.merging(["ttlMs": 3_600_000, "cacheScope": "private"]) }
    case "tools/call":
      guard let name = params?["name"]?.string else {
        sendError(id: id, code: -32602, message: "Invalid params: tools/call needs a name.")
        return
      }
      guard provider.tools.contains(where: { $0.name == name }) else {
        sendError(id: id, code: -32602, message: "Unknown tool: \(name).")
        return
      }
      let arguments = params?["arguments"]
      if let arguments, arguments.object == nil, arguments != .null {
        sendError(id: id, code: -32602, message: "Invalid params: arguments must be an object.")
        return
      }
      let outcome = await ToolCall.$meta.withValue(params?["_meta"]) {
        await provider.call(name, arguments: arguments?.object ?? [:])
      }
      result = ["content": [["type": "text", "text": .string(outcome.text)]], "isError": .bool(outcome.isError)]
    default:
      sendError(id: id, code: -32601, message: "Method not found: \(method).")
      return
    }
    if isModern {
      result = result.merging([
        "resultType": "complete",
        "_meta": [
          "io.modelcontextprotocol/serverInfo": ["name": .string(configuration.name), "version": .string(configuration.version)]
        ],
      ])
    }
    // A cancelled request gets no response, as the protocol asks.
    guard !isCancelled(id) else { return }
    send(["jsonrpc": "2.0", "id": id, "result": result])
  }

  private func initialize(_ params: JSON?) -> JSON {
    let requested = params?["protocolVersion"]?.string ?? ""
    let version = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
    return [
      "protocolVersion": .string(version),
      "capabilities": ["tools": [:]],
      "serverInfo": ["name": .string(configuration.name), "version": .string(configuration.version)],
      "instructions": .string(configuration.instructions),
    ]
  }

  private func isCancelled(_ id: JSON) -> Bool {
    state.withLock { $0.cancelled.contains(id) }
  }

  private func finishRequest(_ id: JSON) {
    let shouldFinish = state.withLock { state -> Bool in
      state.inFlight[id] = nil
      state.cancelled.remove(id)
      return state.inputClosed && state.inFlight.isEmpty
    }
    if shouldFinish { finish() }
  }

  // MARK: Writing

  private func sendError(id: JSON, code: Int, message: String, data: JSON? = nil) {
    var error: [String: JSON] = ["code": .int(Int64(code)), "message": .string(message)]
    if let data { error["data"] = data }
    send(["jsonrpc": "2.0", "id": id, "error": .object(error)])
  }

  /// Writes one frame, whole, before any other. A closed output ends the server.
  private func send(_ message: JSON) {
    var data = message.encodedLine()
    data.append(0x0A)
    let delivered = writeLock.withLock { _ in
      data.withUnsafeBytes { raw -> Bool in
        var offset = 0
        while offset < raw.count {
          let written = write(configuration.output, raw.baseAddress! + offset, raw.count - offset)
          if written > 0 {
            offset += written
            continue
          }
          if written < 0, errno == EINTR { continue }
          if written < 0, errno == EAGAIN {
            var descriptor = pollfd(fd: configuration.output, events: Int16(POLLOUT), revents: 0)
            _ = poll(&descriptor, 1, -1)
            continue
          }
          return false
        }
        return true
      }
    }
    if !delivered { finish() }
  }

  // MARK: Lifetime

  private func inputDidClose() {
    let idle = state.withLock { state -> Bool in
      state.inputClosed = true
      return state.inFlight.isEmpty
    }
    if idle {
      finish()
      return
    }
    // Calls in flight get a short while to answer; then the server ends anyway.
    DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainLimit.timeInterval) { [self] in finish() }
  }

  private func finish() {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      guard !state.finished else { return [] }
      state.finished = true
      for task in state.inFlight.values { task.cancel() }
      defer { state.waiters = [] }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }
}

extension Duration {
  fileprivate var timeInterval: TimeInterval {
    Double(components.seconds) + Double(components.attoseconds) / 1e18
  }
}

/// Ends the process when its parent does, even if stdin is still held open by another process, as can happen
/// after Claude Code is killed.
public enum ParentWatch {
  nonisolated(unsafe) private static var source: (any DispatchSourceProcess)?

  public static func exitWhenParentExits() {
    let parent = getppid()
    let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
    watch.setEventHandler { exit(0) }
    watch.resume()
    source = watch
    // The parent may have exited before the watch began.
    if getppid() != parent { exit(0) }
  }
}

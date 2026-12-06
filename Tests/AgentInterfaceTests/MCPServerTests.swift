import Darwin
import Foundation
import Synchronization
import Testing

@testable import AgentInterface

/// The MCP server's protocol rules from docs/tech-stack.md, "MCP server", driven over pipes.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MCPServerTests {
  /// A tool that waits for the test to release it, so in-flight and cancelled calls are deterministic.
  final class Tools: ToolProvider {
    let started = AsyncStream<String>.makeStream()
    let gate = AsyncStream<Void>.makeStream()
    /// Yields whether each wait call ended cancelled.
    let ended = AsyncStream<Bool>.makeStream()

    let tools = [
      ToolDefinition(
        name: "echo", title: "Echo", description: "Returns its text.",
        inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]], readOnly: true, idempotent: true),
      ToolDefinition(
        name: "wait", title: "Wait", description: "Waits for the test.", inputSchema: ["type": "object"],
        readOnly: true, idempotent: true),
      ToolDefinition(
        name: "fail", title: "Fail", description: "Returns a tool error.", inputSchema: ["type": "object"],
        readOnly: true, idempotent: true),
      ToolDefinition(
        name: "thread", title: "Thread", description: "Returns the Codex thread the call names.",
        inputSchema: ["type": "object"], readOnly: true, idempotent: true),
    ]

    func call(_ name: String, arguments: [String: JSON]) async -> ToolResult {
      switch name {
      case "echo": return ToolResult(text: arguments["text"]?.string ?? "")
      case "fail": return ToolResult(text: "No comment c99.", isError: true)
      case "thread": return ToolResult(text: ToolCall.codexThread(ToolCall.meta) ?? "none")
      default:
        started.continuation.yield(name)
        for await _ in gate.stream { break }
        ended.continuation.yield(Task.isCancelled)
        return ToolResult(text: "waited")
      }
    }
  }

  /// Both ends of a running server.
  final class Wire: @unchecked Sendable {
    /// Kept for the life of the wire: releasing a pipe closes its descriptors, including the server's ends.
    let pipes: [Pipe]
    let toServer: FileHandle
    let fromServer: FileHandle
    let lines: AsyncStream<JSON>
    private var iterator: AsyncStream<JSON>.Iterator
    let finished: Task<Void, Never>

    init(tools: Tools, maximumLineBytes: Int = 4 * 1024 * 1024, modern: Bool = false) {
      let input = Pipe()
      let output = Pipe()
      pipes = [input, output]
      var configuration = MCPServer.Configuration()
      configuration.input = input.fileHandleForReading.fileDescriptor
      configuration.output = output.fileHandleForWriting.fileDescriptor
      configuration.maximumLineBytes = maximumLineBytes
      configuration.modern = modern
      configuration.instructions = "Use the tools."
      let server = MCPServer(configuration: configuration, provider: tools)
      finished = Task.detached { await server.serve() }
      toServer = input.fileHandleForWriting
      fromServer = output.fileHandleForReading
      let (stream, continuation) = AsyncStream<JSON>.makeStream()
      lines = stream
      iterator = stream.makeAsyncIterator()
      let reader = output.fileHandleForReading
      let thread = Thread {
        var buffer = Data()
        while true {
          let chunk = reader.availableData
          if chunk.isEmpty { break }
          buffer.append(chunk)
          while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if let message = try? JSONDecoder().decode(JSON.self, from: Data(line)) { continuation.yield(message) }
          }
        }
        continuation.finish()
      }
      thread.start()
    }

    func send(_ text: String) {
      toServer.write(Data((text + "\n").utf8))
    }

    func send(_ message: JSON) {
      var data = message.encodedLine()
      data.append(0x0A)
      toServer.write(data)
    }

    func next() async -> JSON? {
      await iterator.next()
    }

    func closeInput() {
      try? toServer.close()
    }

    /// Ends the server and the reader before the pipes go, so no thread outlives the test and reads a
    /// descriptor number that a later test reuses.
    func shutDown() async {
      closeInput()
      await finished.value
      try? pipes[1].fileHandleForWriting.close()
      while await iterator.next() != nil {}
    }
  }

  static func call(_ id: Int64, _ name: String, _ arguments: JSON = [:]) -> JSON {
    ["jsonrpc": "2.0", "id": .int(id), "method": "tools/call", "params": ["name": .string(name), "arguments": arguments]]
  }

  @Test func initializeListAndCall() async throws {
    let wire = Wire(tools: Tools())
    wire.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
    let initialized = try #require(await wire.next())
    #expect(initialized["id"] == 1)
    #expect(initialized["result"]?["protocolVersion"] == "2025-06-18")
    #expect(initialized["result"]?["instructions"] == "Use the tools.")
    #expect(initialized["result"]?["capabilities"]?["tools"] == [:])

    wire.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    wire.send(["jsonrpc": "2.0", "id": "list", "method": "tools/list"])
    let list = try #require(await wire.next())
    #expect(list["id"] == "list")
    #expect(list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } == ["echo", "wait", "fail", "thread"])

    wire.send(Self.call(2, "echo", ["text": "hello\nworld"]))
    let echo = try #require(await wire.next())
    #expect(echo["result"]?["content"] == [["type": "text", "text": "hello\nworld"]])
    #expect(echo["result"]?["isError"] == false)
    // Results are markdown only.
    #expect(echo["result"]?["structuredContent"] == nil)

    wire.send(Self.call(3, "fail"))
    let failure = try #require(await wire.next())
    #expect(failure["result"]?["isError"] == true)
    await wire.shutDown()
  }

  /// A tool sees the call's `_meta`, where Codex names the thread it calls from (issue #87).
  @Test func aToolSeesTheCallsMeta() async throws {
    let wire = Wire(tools: Tools())
    // As Codex 0.174.0 sends it, shortened.
    let meta: JSON = [
      "callId": "exec-1", "threadId": "01a24d60-eeb1-7a60-a81a-147eebae62be",
      "x-codex-turn-metadata": ["thread_id": "01a24d60-eeb1-7a60-a81a-147eebae62be", "turn_trigger": "queue"],
    ]
    wire.send(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "thread", "arguments": [:], "_meta": meta]])
    #expect(try #require(await wire.next())["result"]?["content"] == [["type": "text", "text": "01a24d60-eeb1-7a60-a81a-147eebae62be"]])
    // Without Codex's turn metadata, a thread id is not trusted to be Codex's.
    wire.send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "thread", "_meta": ["threadId": "t1"]]])
    #expect(try #require(await wire.next())["result"]?["content"] == [["type": "text", "text": "none"]])
    wire.send(Self.call(3, "thread"))
    #expect(try #require(await wire.next())["result"]?["content"] == [["type": "text", "text": "none"]])
    #expect(ToolCall.codexThread(["x-codex-turn-metadata": ["thread_id": "t2"]]) == "t2")
    #expect(ToolCall.codexThread(["x-codex-turn-metadata": [:], "threadId": "bad id"]) == nil)
    await wire.shutDown()
  }

  @Test func anUnknownVersionGetsTheLatest() async throws {
    let wire = Wire(tools: Tools())
    wire.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2099-01-01"]])
    #expect(await wire.next()?["result"]?["protocolVersion"] == .string(MCPServer.legacyVersions[0]))
    await wire.shutDown()
  }

  /// Claude Code then falls back to `initialize`.
  @Test func serverDiscoverIsNotFoundByDefault() async throws {
    let wire = Wire(tools: Tools())
    wire.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover"])
    #expect(await wire.next()?["error"]?["code"] == -32601)

    let modern = Wire(tools: Tools(), modern: true)
    modern.send(["jsonrpc": "2.0", "id": 1, "method": "server/discover"])
    let discovered = try #require(await modern.next())
    #expect(discovered["result"]?["supportedVersions"]?.array?.first == .string(MCPServer.modernVersion))
    await wire.shutDown()
    await modern.shutDown()
  }

  @Test func malformedMessagesGetTheRightErrors() async throws {
    let wire = Wire(tools: Tools())
    wire.send("not json")
    #expect(await wire.next()?["error"]?["code"] == -32700)
    wire.send("[1, 2]")
    #expect(await wire.next()?["error"]?["code"] == -32600)
    wire.send(#"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#)
    #expect(await wire.next()?["error"]?["code"] == -32600)
    wire.send(#"{"jsonrpc":"2.0","id":2}"#)
    #expect(await wire.next()?["error"]?["code"] == -32600)
    wire.send(["jsonrpc": "2.0", "id": 3, "method": "nope"])
    #expect(await wire.next()?["error"]?["code"] == -32601)
    wire.send(Self.call(4, "nope"))
    #expect(await wire.next()?["error"]?["code"] == -32602)
    wire.send(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "echo", "arguments": "x"]])
    #expect(await wire.next()?["error"]?["code"] == -32602)
    // Still serving afterwards.
    wire.send(["jsonrpc": "2.0", "id": 6, "method": "ping"])
    #expect(await wire.next()?["result"] == [:])
    await wire.shutDown()
  }

  /// A line over the cap is answered with an error and discarded up to its newline, and the next line is
  /// served as usual.
  @Test func anOversizedLineIsDiscarded() async throws {
    let wire = Wire(tools: Tools(), maximumLineBytes: 1_000)
    wire.send(String(repeating: "x", count: 5_000))
    let rejected = try #require(await wire.next())
    #expect(rejected["error"]?["code"] == -32600)
    #expect(rejected["id"] == .null)
    wire.send(["jsonrpc": "2.0", "id": 1, "method": "ping"])
    #expect(await wire.next()?["id"] == 1)
    await wire.shutDown()
  }

  @Test func aDuplicateIDInFlightIsRefused() async throws {
    let tools = Tools()
    let wire = Wire(tools: tools)
    var started = tools.started.stream.makeAsyncIterator()
    wire.send(Self.call(1, "wait"))
    _ = await started.next()
    wire.send(Self.call(1, "echo"))
    #expect(await wire.next()?["error"]?["code"] == -32600)
    tools.gate.continuation.yield()
    #expect(await wire.next()?["result"]?["content"] == [["type": "text", "text": "waited"]])
    await wire.shutDown()
  }

  /// A cancellation right behind its request is not lost, and a cancelled request gets no response.
  @Test func aCancelledCallIsNotAnswered() async throws {
    let tools = Tools()
    let wire = Wire(tools: tools)
    var ended = tools.ended.stream.makeAsyncIterator()
    wire.send(Self.call(1, "wait"))
    wire.send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1]])
    let wasCancelled = await ended.next()
    #expect(wasCancelled == true)
    wire.send(["jsonrpc": "2.0", "id": 2, "method": "ping"])
    // The next response is the ping's: request 1 was never answered.
    let response = await wire.next()
    #expect(response?["id"] == 2)
    await wire.shutDown()
  }

  /// When input closes, a call in flight still answers, then the server ends.
  @Test func closingInputLetsCallsInFlightAnswer() async throws {
    let tools = Tools()
    let wire = Wire(tools: tools)
    var started = tools.started.stream.makeAsyncIterator()
    wire.send(Self.call(1, "wait"))
    _ = await started.next()
    wire.closeInput()
    tools.gate.continuation.yield()
    #expect(await wire.next()?["result"]?["content"] == [["type": "text", "text": "waited"]])
    await wire.finished.value
    await wire.shutDown()
  }

  @Test func closingIdleInputEndsTheServer() async {
    let wire = Wire(tools: Tools())
    wire.closeInput()
    await wire.finished.value
    await wire.shutDown()
  }

  /// Many large responses from concurrent calls arrive whole, one frame at a time.
  @Test func concurrentResponsesNeverInterleave() async throws {
    let wire = Wire(tools: Tools())
    let big = String(repeating: "0123456789abcdef\u{2028}é", count: 20_000)
    for id in 1...12 { wire.send(Self.call(Int64(id), "echo", ["text": .string(big)])) }
    var ids: Set<Int64> = []
    for _ in 1...12 {
      let message = try #require(await wire.next())
      #expect(message["result"]?["content"]?.array?.first?["text"] == .string(big))
      if let id = message["id"]?.int { ids.insert(id) }
    }
    #expect(ids == Set(1...12))
    await wire.shutDown()
  }
}

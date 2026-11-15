import Darwin
import Foundation

/// One long-lived `git cat-file --batch-command`, which reads objects without writing anything.
///
/// Requests run one at a time on a private queue, so callers never block the cooperative thread pool.
/// Close it when done. It also closes when released.
final class CatFile: @unchecked Sendable {
  private let queue = DispatchQueue(label: "dev.diffraction.cat-file")
  // Touched only on `queue`.
  private var pid: pid_t = 0
  private var input: Int32 = -1
  private var output: Int32 = -1
  private var buffer: [UInt8] = []
  private var position = 0
  private var chunk = [UInt8](repeating: 0, count: 262_144)

  init(git: Git, directory: String, disablesFSMonitor: Bool) throws(GitError) {
    var arguments = ["-C", directory, "--no-pager"]
    if disablesFSMonitor { arguments += ["-c", "core.fsmonitor=false"] }
    arguments += ["cat-file", "--batch-command"]
    var stdinPipe: [Int32] = [-1, -1]
    var stdoutPipe: [Int32] = [-1, -1]
    guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0 else { throw .launchFailed("cat-file: no pipes") }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
    var defaultSignals = sigset_t()
    sigemptyset(&defaultSignals)
    sigaddset(&defaultSignals, SIGPIPE)
    posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

    let argv = ([git.executable] + arguments).map { strdup($0) } + [nil]
    let envp = git.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      argv.forEach { free($0) }
      envp.forEach { free($0) }
    }
    let result = posix_spawn(&pid, git.executable, &actions, &attributes, argv, envp)
    Darwin.close(stdinPipe[0])
    Darwin.close(stdoutPipe[1])
    guard result == 0 else {
      Darwin.close(stdinPipe[1])
      Darwin.close(stdoutPipe[0])
      throw .launchFailed("git cat-file could not be started: \(String(cString: strerror(result)))")
    }
    input = stdinPipe[1]
    output = stdoutPipe[0]
    // Writing to a git that exited must fail with EPIPE, not kill this process.
    _ = fcntl(input, F_SETNOSIGPIPE, 1)
  }

  deinit {
    shutDown()
  }

  /// Each object's size, or nil when it is missing.
  func sizes(of ids: [ObjectID]) async throws(GitError) -> [ObjectID: Int?] {
    try await perform { cat throws(GitError) in
      let responses = try cat.pipelined(ids.map { "info \($0.rawValue)" }, readContent: false)
      return Dictionary(zip(ids, responses.map { $0?.size }), uniquingKeysWith: { first, _ in first })
    }
  }

  /// Each object's content, or nil when it is missing.
  func contents(of ids: [ObjectID]) async throws(GitError) -> [ObjectID: [UInt8]?] {
    try await perform { cat throws(GitError) in
      let responses = try cat.pipelined(ids.map { "contents \($0.rawValue)" }, readContent: true)
      return Dictionary(zip(ids, responses.map { $0?.content }), uniquingKeysWith: { first, _ in first })
    }
  }

  func close() async {
    await withCheckedContinuation { continuation in
      queue.async {
        self.shutDown()
        continuation.resume()
      }
    }
  }

  private func perform<T: Sendable>(_ body: @escaping @Sendable (CatFile) throws(GitError) -> T) async throws(GitError) -> T {
    let result: Result<T, GitError> = await withCheckedContinuation { continuation in
      queue.async {
        do throws(GitError) {
          continuation.resume(returning: .success(try body(self)))
        } catch {
          continuation.resume(returning: .failure(error))
        }
      }
    }
    return try result.get()
  }

  /// Writes every command from another thread while reading the responses here, so neither pipe can
  /// fill up and stall git.
  private func pipelined(_ commands: [String], readContent: Bool) throws(GitError) -> [(size: Int, content: [UInt8])?] {
    guard input >= 0 else { throw .launchFailed("git cat-file is closed") }
    guard !commands.isEmpty else { return [] }
    let request = Array(commands.map { $0 + "\n" }.joined().utf8)
    let input = input
    let writer = DispatchGroup()
    // Read only after `writer.wait()`, which orders it after the write.
    final class Outcome: @unchecked Sendable { var succeeded = true }
    let outcome = Outcome()
    DispatchQueue.global(qos: .userInitiated).async(group: writer) {
      outcome.succeeded = CatFile.writeAll(request, to: input)
    }
    var responses: [(size: Int, content: [UInt8])?] = []
    responses.reserveCapacity(commands.count)
    do {
      for _ in commands { responses.append(try response(readContent: readContent)) }
    } catch {
      writer.wait()
      throw error
    }
    writer.wait()
    if !outcome.succeeded { throw .launchFailed("git cat-file stopped") }
    return responses
  }

  private func response(readContent: Bool) throws(GitError) -> (size: Int, content: [UInt8])? {
    let header = try readLine()
    // "<id> <type> <size>", or "<id> missing".
    let fields = header.split(separator: UInt8(ascii: " "))
    if fields.count == 2, fields[1].elementsEqual("missing".utf8) { return nil }
    guard fields.count == 3, let size = Int(String(decoding: fields[2], as: UTF8.self)) else {
      throw .unexpectedOutput(arguments: ["cat-file", "--batch-command"])
    }
    guard readContent else { return (size, []) }
    let content = try read(count: size)
    _ = try read(count: 1)  // The newline after the content.
    return (size, content)
  }

  private static func writeAll(_ bytes: [UInt8], to fd: Int32) -> Bool {
    var offset = 0
    while offset < bytes.count {
      let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
      if written < 0 {
        if errno == EINTR { continue }
        return false
      }
      offset += written
    }
    return true
  }

  private func fill() throws(GitError) {
    if position > 0, position == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      position = 0
    }
    while true {
      let count = chunk.withUnsafeMutableBytes { Darwin.read(output, $0.baseAddress, $0.count) }
      if count > 0 {
        buffer += chunk[0..<count]
        return
      }
      if count < 0, errno == EINTR { continue }
      throw .launchFailed("git cat-file stopped unexpectedly")
    }
  }

  private func readLine() throws(GitError) -> ArraySlice<UInt8> {
    while true {
      if let newline = buffer[position...].firstIndex(of: 0x0A) {
        defer { position = newline + 1 }
        return buffer[position..<newline]
      }
      try fill()
    }
  }

  private func read(count: Int) throws(GitError) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(count)
    while result.count < count {
      if position == buffer.count { try fill() }
      let take = min(count - result.count, buffer.count - position)
      result += buffer[position..<(position + take)]
      position += take
    }
    if position == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      position = 0
    }
    return result
  }

  private func shutDown() {
    guard pid != 0 else { return }
    if input >= 0 { Darwin.close(input) }
    if output >= 0 { Darwin.close(output) }
    input = -1
    output = -1
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    pid = 0
  }
}

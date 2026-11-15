import Darwin
import Foundation

/// The result of running a subprocess to completion.
public struct SubprocessOutput: Sendable, Equatable {
  public var status: Int32
  public var standardOutput: Data
  public var standardError: Data

  public init(status: Int32, standardOutput: Data, standardError: Data) {
    self.status = status
    self.standardOutput = standardOutput
    self.standardError = standardError
  }

  public var standardErrorText: String {
    String(decoding: standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public enum SubprocessError: Error, Equatable, Sendable {
  /// `posix_spawn` failed, for example because the executable does not exist.
  case launchFailed(executable: String, errno: Int32)
  /// The process ran longer than its time limit and was killed.
  case timedOut(executable: String)
}

/// Runs a process with `posix_spawn`, reads stdout and stderr to the end, then reaps the child with `waitpid`.
///
/// This avoids `Process.waitUntilExit()`, which spins the run loop and added about 135 ms to every call
/// in a spike on macOS 27 (see docs/tech-stack.md, "Running git").
public enum Subprocess {
  /// Runs `executable` with `arguments` and the exact `environment` given.
  ///
  /// Stdin is `/dev/null`. The child gets its own process group, so a timeout or task cancellation
  /// kills it and anything it started. Only stdin, stdout, and stderr are inherited.
  public static func run(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration? = nil,
    stopWhen: (@Sendable (_ newOutput: Data) -> Bool)? = nil
  ) async throws -> SubprocessOutput {
    let child = ChildHandle()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(
            with: Result {
              try runBlocking(
                executable: executable,
                arguments: arguments,
                environment: environment,
                timeout: timeout,
                stopWhen: stopWhen,
                child: child
              )
            }
          )
        }
      }
    } onCancel: {
      child.kill(SIGTERM)
    }
  }

  private static func runBlocking(
    executable: String,
    arguments: [String],
    environment: [String: String],
    timeout: Duration?,
    stopWhen: (@Sendable (Data) -> Bool)?,
    child: ChildHandle
  ) throws -> SubprocessOutput {
    var stdoutPipe: [Int32] = [-1, -1]
    var stderrPipe: [Int32] = [-1, -1]
    guard pipe(&stdoutPipe) == 0 else { throw SubprocessError.launchFailed(executable: executable, errno: errno) }
    guard pipe(&stderrPipe) == 0 else {
      let error = errno
      close(stdoutPipe[0])
      close(stdoutPipe[1])
      throw SubprocessError.launchFailed(executable: executable, errno: error)
    }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
    posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    // Only the descriptors set up above are inherited. The child gets default signal handling
    // (the CLI's MCP server ignores SIGPIPE) and its own process group.
    let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
    posix_spawnattr_setflags(&attributes, Int16(flags))
    posix_spawnattr_setpgroup(&attributes, 0)
    var defaultSignals = sigset_t()
    sigemptyset(&defaultSignals)
    sigaddset(&defaultSignals, SIGPIPE)
    posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
    var emptyMask = sigset_t()
    sigemptyset(&emptyMask)
    posix_spawnattr_setsigmask(&attributes, &emptyMask)

    let argv = ([executable] + arguments).map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      argv.forEach { free($0) }
      envp.forEach { free($0) }
    }

    var pid: pid_t = 0
    let spawnResult = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
    close(stdoutPipe[1])
    close(stderrPipe[1])
    guard spawnResult == 0 else {
      close(stdoutPipe[0])
      close(stderrPipe[0])
      throw SubprocessError.launchFailed(executable: executable, errno: spawnResult)
    }
    child.started(pid)

    let deadline = timeout.map { ContinuousClock.now + $0 }
    var stopped = false
    let (standardOutput, standardError, timedOut) = readToEnd(
      stdout: stdoutPipe[0],
      stderr: stderrPipe[0],
      deadline: deadline,
      onTimeout: { child.kill(SIGKILL) },
      shouldStop: stopWhen.map { stopWhen in
        { data in
          guard stopWhen(data) else { return false }
          stopped = true
          child.kill(SIGKILL)
          return true
        }
      }
    )
    close(stdoutPipe[0])
    close(stderrPipe[0])

    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    child.finished()

    if timedOut { throw SubprocessError.timedOut(executable: executable) }
    return SubprocessOutput(
      // A process stopped on purpose counts as a success: the caller has what it needed.
      status: stopped ? 0 : exitStatus(status),
      standardOutput: standardOutput,
      standardError: standardError
    )
  }

  /// Reads both pipes until both reach end of file, or until the deadline passes.
  private static func readToEnd(
    stdout: Int32,
    stderr: Int32,
    deadline: ContinuousClock.Instant?,
    onTimeout: () -> Void,
    shouldStop: ((Data) -> Bool)? = nil
  ) -> (Data, Data, Bool) {
    var output = Data()
    var errorOutput = Data()
    var fds = [
      pollfd(fd: stdout, events: Int16(POLLIN), revents: 0),
      pollfd(fd: stderr, events: Int16(POLLIN), revents: 0),
    ]
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while fds.contains(where: { $0.fd >= 0 }) {
      var waitMilliseconds: Int32 = -1
      if let deadline {
        let remaining = ContinuousClock.now.duration(to: deadline)
        if remaining <= .zero {
          onTimeout()
          return (output, errorOutput, true)
        }
        let (seconds, attoseconds) = remaining.components
        waitMilliseconds = Int32(clamping: seconds * 1_000 + attoseconds / 1_000_000_000_000_000 + 1)
      }
      let ready = poll(&fds, nfds_t(fds.count), waitMilliseconds)
      if ready == -1 {
        if errno == EINTR { continue }
        break
      }
      if ready == 0 { continue }
      for index in fds.indices where fds[index].fd >= 0 && fds[index].revents != 0 {
        let count = buffer.withUnsafeMutableBytes { read(fds[index].fd, $0.baseAddress, $0.count) }
        if count > 0 {
          if index == 0 {
            output.append(contentsOf: buffer[0..<count])
            if let shouldStop, shouldStop(Data(buffer[0..<count])) { return (output, errorOutput, false) }
          } else {
            errorOutput.append(contentsOf: buffer[0..<count])
          }
        } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
          fds[index].fd = -1
        }
      }
    }
    return (output, errorOutput, false)
  }

  private static func exitStatus(_ status: Int32) -> Int32 {
    let signal = status & 0x7F
    if signal == 0 { return (status >> 8) & 0xFF }
    return 128 + signal
  }
}

/// Shares a running child's pid with the cancellation handler.
private final class ChildHandle: @unchecked Sendable {
  private let lock = NSLock()
  private var pid: pid_t?
  private var pendingSignal: Int32?

  func started(_ pid: pid_t) {
    let signal = lock.withLock {
      self.pid = pid
      return pendingSignal
    }
    if let signal { Darwin.kill(-pid, signal) }
  }

  func finished() {
    lock.withLock { pid = nil }
  }

  /// Signals the child's process group, or remembers the signal if the child has not started yet.
  func kill(_ signal: Int32) {
    let pid = lock.withLock {
      if pid == nil { pendingSignal = signal }
      return pid
    }
    if let pid { Darwin.kill(-pid, signal) }
  }
}

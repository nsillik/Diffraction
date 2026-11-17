import Darwin
import Foundation

/// Writes one message into a Claude Code session's inbox socket (see docs/agentic-features.md, "Live push").
///
/// The session reads newline-delimited JSON. One user message is one line:
/// `{"type":"user","message":{"role":"user","content":"…"}}`. The socket answers nothing, so a successful
/// write proves only that the session's process accepted the bytes.
public enum InboxSocket {
  /// The line for a message, newline included.
  public static func line(for text: String) -> Data {
    let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
    // A dictionary of strings always serialises.
    var data = try! JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    data.append(0x0A)
    return data
  }

  /// Connects, writes the message, and closes. It blocks for at most about `timeout` on a session that
  /// stops reading, so call it off the main actor.
  ///
  /// The path must be a socket owned by this user, so a stale or planted path is refused before connecting.
  /// The process listening on it must be `pid`, the session's own: a recorded path can later belong to another
  /// session that reuses a process id, and every session is owned by this user. Nothing is written otherwise.
  public static func push(
    _ text: String, to path: String, listenerPID pid: Int32, timeout: Duration = .seconds(2)
  ) throws(InboxError) {
    try check(path)
    let data = line(for: text)

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw .failed("socket", errno: errno) }
    defer { close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var limit = timeval(tv_sec: Int(timeout.components.seconds), tv_usec: Int32(timeout.components.attoseconds / 1_000_000_000_000))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .pathTooLong(path) }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: bytes)
      buffer[bytes.count] = 0
    }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else { throw .failed("connect", errno: errno) }

    var peer: pid_t = 0
    var length = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 else { throw .failed("peer", errno: errno) }
    guard peer == pid else { throw .wrongListener(expected: pid, found: peer) }

    var written = 0
    while written < data.count {
      let result = data.withUnsafeBytes { buffer in
        write(fd, buffer.baseAddress!.advanced(by: written), data.count - written)
      }
      if result < 0 {
        if errno == EINTR { continue }
        throw errno == EAGAIN ? .timedOut : .failed("write", errno: errno)
      }
      written += result
    }
    shutdown(fd, SHUT_WR)
  }

  /// Refuses anything but a socket this user owns.
  static func check(_ path: String) throws(InboxError) {
    guard SessionEnvironment.isPlausibleSocketPath(path) else { throw .pathTooLong(path) }
    var info = stat()
    guard lstat(path, &info) == 0 else { throw .failed("stat", errno: errno) }
    guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else { throw .notASocket(path) }
  }
}

public enum InboxError: Error, Equatable, Sendable, LocalizedError {
  case notASocket(String)
  case pathTooLong(String)
  case timedOut
  /// Another process than the session's listens on the socket.
  case wrongListener(expected: Int32, found: Int32)
  case failed(String, errno: Int32)

  public var errorDescription: String? {
    switch self {
    case let .notASocket(path): "\(path) is not the session's inbox socket."
    case let .pathTooLong(path): "The session's socket path is not usable: \(path)"
    case .timedOut: "The session did not take the message in time."
    case let .wrongListener(expected, found):
      "The socket belongs to process \(found), not to the session's process \(expected), so nothing was written."
    case let .failed(step, code): "Could not reach the session (\(step): \(String(cString: strerror(code))))."
    }
  }
}

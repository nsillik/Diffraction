import CryptoKit
import Darwin
import Foundation

/// A Git LFS clean filter that turns content into its pointer without writing anything.
///
/// git runs a repository's LFS filter whenever it reads a working-tree file that `.gitattributes` marks
/// `filter=lfs`, such as for `diff-index -p` or `hash-object`. The real filter, `git-lfs filter-process`,
/// also stores the content in `.git/lfs/objects`, which breaks the rule that Diffraction never writes into
/// a repository. Working-tree git calls therefore replace `filter.lfs.process` with this filter, which
/// produces the same pointer and writes nothing (see docs/tech-stack.md, "Running git").
///
/// It runs as `diffraction lfs-pointer-filter`, a hidden mode of the CLI. The CLI ships inside the app at a
/// known path, so the app needs no extra helper or interpreter, and the CLI can point git at itself.
public enum LFSPointerFilter {
  /// The CLI argument that runs the filter.
  public static let subcommand = "lfs-pointer-filter"

  /// The CLI that serves the filter: the app's bundled CLI, or this process when it is the CLI.
  public static func defaultExecutable(bundle: Bundle = .main) -> String? {
    let bundled = bundle.bundleURL.appendingPathComponent("Contents/Helpers/diffraction").path
    if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
    if let executable = bundle.executablePath, (executable as NSString).lastPathComponent == "diffraction" {
      return executable
    }
    return nil
  }

  /// The `-c` arguments that make git use the filter served by `executable`.
  public static func gitConfiguration(executable: String) -> [String] {
    // git runs the value through the shell, so the path is single-quoted.
    let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return ["-c", "filter.lfs.process=\(quoted) \(subcommand)"]
  }

  /// Serves git's long-running filter protocol, version 2, on stdin and stdout until git closes stdin.
  public static func serve(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) throws(FilterError) {
    var reader = PacketReader(fd: input)
    let writer = PacketWriter(fd: output)

    guard try reader.readList() == ["git-filter-client", "version=2"] else { throw .protocolError("handshake") }
    try writer.write(text: "git-filter-server")
    try writer.write(text: "version=2")
    try writer.flush()
    _ = try reader.readList()
    try writer.write(text: "capability=clean")
    try writer.flush()

    while true {
      guard let header = try reader.readListOrEnd() else { return }
      guard header.contains("command=clean") else { throw .protocolError("only clean is supported") }
      var pointer = PointerBuilder()
      while let packet = try reader.read() { pointer.append(packet) }
      try writer.write(text: "status=success")
      try writer.flush()
      try writer.write(data: pointer.finish())
      try writer.flush()
      // An empty list keeps the status "success".
      try writer.flush()
    }
  }

  /// Hashes content as it streams in, keeping only enough to recognise an existing pointer.
  struct PointerBuilder {
    private var hash = SHA256()
    private var size = 0
    private var prefix: [UInt8] = []
    static let pointerLimit = 1024
    static let version = Array("version https://git-lfs.github.com/spec/v1".utf8)

    mutating func append(_ bytes: [UInt8]) {
      hash.update(data: bytes)
      size += bytes.count
      if prefix.count <= PointerBuilder.pointerLimit { prefix += bytes.prefix(PointerBuilder.pointerLimit + 1 - prefix.count) }
    }

    /// The pointer. Empty content stays empty, and content that is already a pointer passes through
    /// unchanged, as git-lfs does.
    mutating func finish() -> [UInt8] {
      if size == 0 { return [] }
      if size < PointerBuilder.pointerLimit, prefix.starts(with: PointerBuilder.version) { return prefix }
      let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
      return Array("version https://git-lfs.github.com/spec/v1\noid sha256:\(digest)\nsize \(size)\n".utf8)
    }
  }

  public enum FilterError: Error, Equatable {
    case protocolError(String)
    case io(Int32)
  }

  /// Reads pkt-lines: a four-digit hex length that includes itself, then the payload. `0000` is a flush.
  struct PacketReader {
    let fd: Int32
    private var buffer: [UInt8] = []
    private var position = 0

    init(fd: Int32) {
      self.fd = fd
    }

    /// The next packet, nil for a flush, or `.end` when the input closed at a packet boundary.
    private mutating func next() throws(FilterError) -> Packet {
      guard let lengthBytes = try take(4, allowEnd: true) else { return .end }
      guard let length = Int(String(decoding: lengthBytes, as: UTF8.self), radix: 16) else {
        throw .protocolError("bad packet length")
      }
      if length == 0 { return .flush }
      guard length > 4, let payload = try take(length - 4, allowEnd: false) else {
        throw .protocolError("bad packet length")
      }
      return .data(payload)
    }

    enum Packet {
      case data([UInt8])
      case flush
      case end
    }

    mutating func read() throws(FilterError) -> [UInt8]? {
      switch try next() {
      case let .data(payload): return payload
      case .flush: return nil
      case .end: throw .protocolError("input ended inside a list")
      }
    }

    mutating func readList() throws(FilterError) -> [String] {
      guard let list = try readListOrEnd() else { throw .protocolError("input ended") }
      return list
    }

    /// Text packets up to a flush, without their newlines. Nil when the input closed instead.
    mutating func readListOrEnd() throws(FilterError) -> [String]? {
      var lines: [String] = []
      while true {
        switch try next() {
        case let .data(payload):
          var text = payload
          if text.last == 0x0A { text.removeLast() }
          lines.append(String(decoding: text, as: UTF8.self))
        case .flush: return lines
        case .end:
          if lines.isEmpty { return nil }
          throw .protocolError("input ended inside a list")
        }
      }
    }

    private mutating func take(_ count: Int, allowEnd: Bool) throws(FilterError) -> [UInt8]? {
      while buffer.count - position < count {
        if position > 0 {
          buffer.removeFirst(position)
          position = 0
        }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let read = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if read < 0 {
          if errno == EINTR { continue }
          throw .io(errno)
        }
        if read == 0 {
          if allowEnd, buffer.count == position { return nil }
          throw .protocolError("input ended inside a packet")
        }
        buffer += chunk[0..<read]
      }
      defer { position += count }
      return Array(buffer[position..<(position + count)])
    }
  }

  struct PacketWriter {
    let fd: Int32
    static let maximumPayload = 65_516

    func write(text: String) throws(FilterError) {
      try packet(Array((text + "\n").utf8))
    }

    func write(data: [UInt8]) throws(FilterError) {
      var start = 0
      while start < data.count {
        let end = min(start + PacketWriter.maximumPayload, data.count)
        try packet(Array(data[start..<end]))
        start = end
      }
    }

    func flush() throws(FilterError) {
      try writeAll(Array("0000".utf8))
    }

    private func packet(_ payload: [UInt8]) throws(FilterError) {
      try writeAll(Array(String(format: "%04x", payload.count + 4).utf8) + payload)
    }

    private func writeAll(_ bytes: [UInt8]) throws(FilterError) {
      var offset = 0
      while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written < 0 {
          if errno == EINTR { continue }
          throw .io(errno)
        }
        offset += written
      }
    }
  }
}

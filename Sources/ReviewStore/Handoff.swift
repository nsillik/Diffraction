import Darwin
import Foundation
import Security

/// One-time tokens that let the app tell a `diffraction` command the user ran from a URL any web page sent.
///
/// The CLI writes a token file into a directory only this user can write, then puts the token in the URL.
/// The app accepts a URL as the user's own request only if the token file exists, names the same
/// repository, is recent, and is owned by this user. The app deletes the file, so a token works once.
/// A web page can invoke the URL scheme but cannot create files in the user's Application Support folder.
///
/// A token issued inside a Claude Code session also carries that session (``SessionEnvironment``), so the
/// window's review is tied to the agent that opened it. The session travels only in the file, never in the
/// URL, so a link from elsewhere cannot choose where a review is pushed.
public struct Handoff: Sendable {
  /// The folder that holds token files.
  public var directory: URL
  /// How long a token stays valid.
  public var lifetime: Duration

  public init(directory: URL, lifetime: Duration = .seconds(120)) {
    self.directory = directory
    self.lifetime = lifetime
  }

  /// `~/Library/Application Support/Diffraction/Handoff`, shared by the app and the CLI.
  public static var standard: Handoff {
    Handoff(directory: SupportDirectory.url.appendingPathComponent("Handoff", isDirectory: true))
  }

  public enum Failure: Error, Equatable, Sendable, LocalizedError {
    case unsafeDirectory(String)
    case writeFailed(String, errno: Int32)
    case randomFailed

    public var errorDescription: String? {
      switch self {
      case let .unsafeDirectory(path):
        "\(path) must be a folder owned by you that no one else can write to."
      case let .writeFailed(path, code): "Could not write \(path): \(String(cString: strerror(code)))"
      case .randomFailed: "Could not generate a random token."
      }
    }
  }

  /// A token is 32 random bytes as lowercase hex.
  public static func isWellFormedToken(_ token: String) -> Bool {
    token.utf8.count == 64 && token.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }

  /// What a redeemed token tells the app.
  public struct Grant: Equatable, Sendable {
    /// The Claude Code session the CLI ran in, if it ran in one.
    public var session: SessionEnvironment?

    public init(session: SessionEnvironment? = nil) {
      self.session = session
    }
  }

  /// Writes a token file for `repositoryPath` and returns the token. Called by the CLI, with the Claude Code
  /// session it runs in, if any.
  public func issue(
    for repositoryPath: String, session: SessionEnvironment? = nil, now: Date = Date()
  ) throws(Failure) -> String {
    try prepareDirectory()
    removeExpired(now: now)

    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw .randomFailed }
    let token = bytes.map { String(format: "%02x", $0) }.joined()

    let record = Record(repository: repositoryPath, created: now.timeIntervalSince1970, session: session)
    // JSONEncoder cannot fail on plain strings and numbers.
    let data = try! JSONEncoder().encode(record)
    let path = directory.appendingPathComponent(token).path
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw .writeFailed(path, errno: errno) }
    defer { close(fd) }
    let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    guard written == data.count else { throw .writeFailed(path, errno: errno) }
    return token
  }

  /// Consumes a token. Returns true only if it was issued for `repositoryPath`, is unexpired, and is this
  /// user's file. The token file is deleted either way.
  public func redeem(_ token: String, for repositoryPath: String, now: Date = Date()) -> Bool {
    redeemGrant(token, for: repositoryPath, now: now) != nil
  }

  /// Consumes a token, as ``redeem(_:for:now:)`` does, and returns what it carries, or nil if it is not valid.
  /// Called by the app.
  public func redeemGrant(_ token: String, for repositoryPath: String, now: Date = Date()) -> Grant? {
    guard Handoff.isWellFormedToken(token), directoryIsSafe() else { return nil }
    let path = directory.appendingPathComponent(token).path
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer {
      close(fd)
      unlink(path)
    }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFREG,
      info.st_size < 16384
    else { return nil }
    var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
    guard read(fd, &buffer, buffer.count) == buffer.count,
      let record = try? JSONDecoder().decode(Record.self, from: Data(buffer))
    else { return nil }

    let age = now.timeIntervalSince1970 - record.created
    let lifetimeSeconds = Double(lifetime.components.seconds)
    guard record.repository == repositoryPath && age >= -5 && age <= lifetimeSeconds else { return nil }
    // A session whose values could not be real is dropped, and the token still opens the repository.
    let session = record.session.flatMap { session in
      SessionEnvironment(environment: [
        "CLAUDE_CODE_SESSION_ID": session.id,
        "CLAUDE_CODE_MESSAGING_SOCKET": session.socketPath ?? "",
        "CLAUDE_CONFIG_DIR": session.configDirectory ?? "",
      ])
    }
    return Grant(session: session)
  }

  private struct Record: Codable {
    var repository: String
    var created: Double
    var session: SessionEnvironment?
  }

  /// Creates the folder with owner-only permissions, or checks an existing one.
  private func prepareDirectory() throws(Failure) {
    let path = directory.path
    try? FileManager.default.createDirectory(
      at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
    if mkdir(path, 0o700) != 0 && errno != EEXIST { throw .writeFailed(path, errno: errno) }
    guard directoryIsSafe() else { throw .unsafeDirectory(path) }
  }

  /// The folder must be a real directory owned by this user, with no group or other write access.
  private func directoryIsSafe() -> Bool {
    var info = stat()
    guard lstat(directory.path, &info) == 0 else { return false }
    return (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid() && (info.st_mode & 0o022) == 0
  }

  /// Deletes token files older than the lifetime, so abandoned handoffs do not pile up.
  private func removeExpired(now: Date) {
    let limit = now.addingTimeInterval(-Double(lifetime.components.seconds))
    let files = (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    for file in files where Handoff.isWellFormedToken(file.lastPathComponent) {
      let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      if let modified, modified < limit { unlink(file.path) }
    }
  }
}

/// `~/Library/Application Support/Diffraction`, where the database and other shared files live.
public enum SupportDirectory {
  public static var url: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    return base.appendingPathComponent("Diffraction", isDirectory: true)
  }
}

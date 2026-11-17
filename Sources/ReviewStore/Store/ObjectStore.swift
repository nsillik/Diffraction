import Darwin
import Foundation
import Git
import zlib

/// The git objects Diffraction keeps for its reviews, outside the user's repository.
///
/// Each review has its own plain object folder, `objects/<repository key>/<review id>/objects`, next to the
/// database (see docs/agentic-features.md, "Snapshots"). Blobs are written here in process, as zlib-compressed
/// loose objects, exactly as git would store them. No git process writes here, and nothing is ever written
/// into the repository, so the repository's own objects are never touched or freshened.
///
/// A comment's file content is written here when the comment is made, so the comment keeps what it referred
/// to whatever happens to the repository.
public struct ObjectStore: Sendable {
  /// The folder that holds a folder per repository.
  public let root: URL

  public init(root: URL) {
    self.root = root
  }

  /// A review's object folder. Git reads it as `GIT_OBJECT_DIRECTORY`.
  public func directory(repositoryKey: String, review: ReviewID) -> URL {
    root.appendingPathComponent(repositoryKey, isDirectory: true)
      .appendingPathComponent(String(review.rawValue), isDirectory: true)
      .appendingPathComponent("objects", isDirectory: true)
  }

  public func directory(for review: Review) -> URL {
    directory(repositoryKey: review.repositoryKey, review: review.id)
  }

  /// Writes `bytes` as a blob and returns its id. A blob that is already there is not written again.
  @discardableResult
  public func writeBlob(_ bytes: [UInt8], format: ObjectFormat, into directory: URL) throws(ObjectStoreError)
    -> ObjectID
  {
    try writeObject(type: "blob", bytes, format: format, into: directory)
  }

  /// Writes an object of a type, such as `tree`, and returns its id. One that is already there is not written
  /// again.
  @discardableResult
  public func writeObject(
    type: String, _ bytes: [UInt8], format: ObjectFormat, into directory: URL
  ) throws(ObjectStoreError) -> ObjectID {
    let id = GitHash.objectID(type: type, bytes, like: ObjectStore.example(format))
    let path = objectPath(id, in: directory)
    var info = stat()
    if lstat(path, &info) == 0 { return id }

    let folder = (path as NSString).deletingLastPathComponent
    try makeDirectories(folder)
    let compressed = try ObjectStore.deflate(header: Array("\(type) \(bytes.count)".utf8) + [0], body: bytes)

    // Write a temporary file beside the object, then rename it into place, so a reader never sees half an
    // object. Another process writing the same blob at once renames identical bytes over it, which is fine.
    var template = Array((folder + "/tmp_obj_XXXXXX").utf8CString)
    let fd = mkstemp(&template)
    guard fd >= 0 else { throw .writeFailed(folder, errno: errno) }
    let temporary = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    var succeeded = false
    defer {
      close(fd)
      if !succeeded { unlink(temporary) }
    }
    let written = compressed.withUnsafeBytes { buffer -> Bool in
      var offset = 0
      while offset < buffer.count {
        let result = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if result < 0 {
          if errno == EINTR { continue }
          return false
        }
        offset += result
      }
      return true
    }
    // Objects are read-only, as git makes them. The database row that names this object commits only after
    // this returns, so the bytes are flushed first.
    guard written, fsync(fd) == 0, fchmod(fd, 0o444) == 0 else { throw .writeFailed(temporary, errno: errno) }
    guard rename(temporary, path) == 0 else { throw .writeFailed(path, errno: errno) }
    succeeded = true
    return id
  }

  /// Reads a blob written by ``writeBlob(_:format:into:)``, and checks that it hashes to its id.
  public func readBlob(_ id: ObjectID, from directory: URL) throws(ObjectStoreError) -> [UInt8] {
    let path = objectPath(id, in: directory)
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw errno == ENOENT ? .missing(id) : .readFailed(path, errno: errno) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw .readFailed(path, errno: errno) }
    guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= ObjectStore.maximumBlobBytes else {
      throw .corrupt(id)
    }
    var compressed = [UInt8](repeating: 0, count: Int(info.st_size))
    var offset = 0
    while offset < compressed.count {
      let result = compressed.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, $0.count - offset) }
      if result < 0, errno == EINTR { continue }
      guard result > 0 else { throw .readFailed(path, errno: result < 0 ? errno : EIO) }
      offset += result
    }

    let object = try ObjectStore.inflate(compressed, limit: ObjectStore.maximumBlobBytes + 64, id: id)
    guard let nul = object.firstIndex(of: 0) else { throw .corrupt(id) }
    let header = String(decoding: object[..<nul], as: UTF8.self)
    let body = Array(object[(nul + 1)...])
    guard header == ObjectStore.headerText(count: body.count),
      ObjectStore.blobID(body, format: ObjectFormat(of: id)) == id
    else { throw .corrupt(id) }
    return body
  }

  /// Deletes a review's objects. Nothing else refers to them.
  public func removeObjects(of review: Review) throws(ObjectStoreError) {
    let folder = directory(for: review).deletingLastPathComponent()
    do {
      try FileManager.default.removeItem(at: folder)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch {
      throw .writeFailed(folder.path, errno: EIO)
    }
  }

  /// Larger blobs are refused when read back. The diff view never shows text over 10 MB.
  static let maximumBlobBytes = 64 * 1024 * 1024

  func objectPath(_ id: ObjectID, in directory: URL) -> String {
    let hex = id.rawValue
    return directory.path + "/" + hex.prefix(2) + "/" + hex.dropFirst(2)
  }

  static func blobID(_ bytes: [UInt8], format: ObjectFormat) -> ObjectID {
    GitHash.blobID(bytes, like: example(format))
  }

  /// GitHash picks SHA-256 when its example id has 64 characters.
  static func example(_ format: ObjectFormat) -> ObjectID? {
    format == .sha256 ? ObjectID(String(repeating: "0", count: 64)) : nil
  }

  /// Whether the review's folder holds an object.
  public func contains(_ id: ObjectID, in directory: URL) -> Bool {
    var info = stat()
    return lstat(objectPath(id, in: directory), &info) == 0
  }

  static func headerText(count: Int) -> String { "blob \(count)" }

  static func header(count: Int) -> [UInt8] { Array(headerText(count: count).utf8) + [0] }

  /// Creates each missing folder with owner-only permissions.
  private func makeDirectories(_ path: String) throws(ObjectStoreError) {
    var info = stat()
    if stat(path, &info) == 0 { return }
    try makeDirectories((path as NSString).deletingLastPathComponent)
    if mkdir(path, 0o700) != 0 && errno != EEXIST { throw .writeFailed(path, errno: errno) }
  }

  /// Compresses header and body as one zlib stream, at git's default level for loose objects.
  static func deflate(header: [UInt8], body: [UInt8]) throws(ObjectStoreError) -> [UInt8] {
    var stream = z_stream()
    guard deflateInit_(&stream, 1, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      throw .compression
    }
    defer { deflateEnd(&stream) }
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(header.count + body.count))))
    var status = Z_OK
    output.withUnsafeMutableBufferPointer { out in
      stream.next_out = out.baseAddress
      stream.avail_out = uInt(out.count)
      header.withUnsafeBufferPointer { input in
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
        stream.avail_in = uInt(input.count)
        status = zlib.deflate(&stream, Z_NO_FLUSH)
      }
      guard status == Z_OK else { return }
      body.withUnsafeBufferPointer { input in
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
        stream.avail_in = uInt(input.count)
        status = zlib.deflate(&stream, Z_FINISH)
      }
    }
    guard status == Z_STREAM_END else { throw .compression }
    output.removeSubrange(Int(stream.total_out)...)
    return output
  }

  /// Decompresses a whole zlib stream, refusing output past `limit`.
  static func inflate(_ compressed: [UInt8], limit: Int, id: ObjectID) throws(ObjectStoreError) -> [UInt8] {
    var stream = z_stream()
    guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
      throw .compression
    }
    defer { inflateEnd(&stream) }
    var output: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    var status = Z_OK
    compressed.withUnsafeBufferPointer { input in
      stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
      stream.avail_in = uInt(input.count)
      while status == Z_OK {
        chunk.withUnsafeMutableBufferPointer { out in
          stream.next_out = out.baseAddress
          stream.avail_out = uInt(out.count)
          status = zlib.inflate(&stream, Z_NO_FLUSH)
          output.append(contentsOf: out[0..<(out.count - Int(stream.avail_out))])
        }
        // A truncated stream ends the loop with Z_BUF_ERROR, when inflate can make no more progress.
        if output.count > limit { break }
      }
    }
    guard status == Z_STREAM_END, output.count <= limit else { throw .corrupt(id) }
    return output
  }
}

public enum ObjectStoreError: Error, Equatable, Sendable, LocalizedError {
  case writeFailed(String, errno: Int32)
  case readFailed(String, errno: Int32)
  /// The object is not in the review's folder.
  case missing(ObjectID)
  /// The object's file does not decompress to a blob with its id.
  case corrupt(ObjectID)
  case compression

  public var errorDescription: String? {
    switch self {
    case let .writeFailed(path, code): "Could not write \(path): \(String(cString: strerror(code)))"
    case let .readFailed(path, code): "Could not read \(path): \(String(cString: strerror(code)))"
    case let .missing(id): "The review's copy of object \(id.short) is missing."
    case let .corrupt(id): "The review's copy of object \(id.short) is damaged."
    case .compression: "Could not compress or decompress a git object."
    }
  }
}

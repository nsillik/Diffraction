import Foundation

/// The image formats Diffraction draws: PNG, JPEG, HEIC, GIF (its first frame), and TIFF (see
/// docs/base-features.md, "Image diff").
public enum ImageFormat: String, Hashable, Sendable, CaseIterable {
  case png, jpeg, heic, gif, tiff

  /// The format a path's extension names, if it is one of these.
  public init?(path: String) {
    switch (path as NSString).pathExtension.lowercased() {
    case "png": self = .png
    case "jpg", "jpeg": self = .jpeg
    case "heic", "heif": self = .heic
    case "gif": self = .gif
    case "tif", "tiff": self = .tiff
    default: return nil
    }
  }

  /// How many pixels make a point, from a name like `icon@2x.png`. Snapshot tests name their images so.
  public static func scale(of path: String) -> Int {
    let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    for scale in [3, 2] where name.hasSuffix("@\(scale)x") { return scale }
    return 1
  }
}

/// The limits on loading an image's bytes.
public enum ImageLimits {
  /// The largest image file loaded. Larger ones say so instead of being decoded.
  public static let fileBytes = 256 * 1024 * 1024
}

extension DiffFile {
  /// The image format of a file the diff does not show as text, by its extension. Nil for text files and for
  /// binaries that are not images.
  public var imageFormat: ImageFormat? {
    switch content {
    case .binary, .tooLarge, .lfs: ImageFormat(path: path)
    default: nil
    }
  }
}

extension Git {
  /// One side of an image file's bytes: the blob, or the working-tree file, which must still match the blob
  /// the document listed. At most ``ImageLimits/fileBytes``.
  public func imageBytes(_ request: ContentRequest, in repository: Repository) async throws -> Data {
    let file = request.file
    guard let side = file.side(request.side), let blob = side.blob else {
      throw DiffClientError.noContent(path: file.path, side: request.side)
    }
    // A file in Git LFS is read from its content, never from the pointer git holds (issue #71).
    if case let .lfs(old, new) = file.content {
      guard let pointer = request.side == .old ? old : new else {
        throw DiffClientError.noContent(path: file.path, side: request.side)
      }
      return try await lfsContent(
        pointer, path: side.path,
        isWorkingTreeSide: request.side == .new && request.comparison.head == .workingTree, in: repository)
    }
    if request.side == .new, request.comparison.head == .workingTree {
      // Read straight into `Data`, which is hashed as it is, so a large image is held once.
      let path = repository.topLevel + "/" + side.path
      guard let handle = FileHandle(forReadingAtPath: path) else { throw GitError.contentUnavailable(path: file.path) }
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: ImageLimits.fileBytes + 1) else {
        throw GitError.contentUnavailable(path: file.path)
      }
      guard data.count <= ImageLimits.fileBytes else {
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? data.count
        throw ImageLoadError.tooLarge(byteCount: size)
      }
      guard GitHash.blobID(data, like: blob) == blob else { throw GitError.contentChanged(path: file.path) }
      return data
    }
    let size = try await run(["cat-file", "-s", blob.rawValue], in: repository)
    guard size.status == 0 else { throw GitError.contentUnavailable(path: file.path) }
    let count = Int(String(decoding: size.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    guard count <= ImageLimits.fileBytes else { throw ImageLoadError.tooLarge(byteCount: count) }
    return Data(try await objectBytes(blob, path: file.path, in: repository))
  }
}

public enum ImageLoadError: Error, Equatable, Sendable, LocalizedError {
  case tooLarge(byteCount: Int)

  public var errorDescription: String? {
    switch self {
    case let .tooLarge(byteCount):
      "The image is too large to show (\(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)))."
    }
  }
}

import CryptoKit
import Foundation

/// Rebuilds a file's new side from its base and its hunks, as the row-identity spike did.
///
/// The result is exactly what git compared, even if the working tree changed after git ran. Its blob id
/// must match the one git printed, which ``Git/rebuiltContent(base:patch:expected:)`` checks.
enum Rebuild {
  static func newSide(base: [UInt8], hunks: [UInt8]) throws(GitError) -> [UInt8] {
    let starts = FileContent.lineStarts(base)
    let baseLineCount = starts.count - 1
    var output: [UInt8] = []
    output.reserveCapacity(base.count + hunks.count)
    var nextBase = 1

    func copyBase(through last: Int) {
      guard last >= nextBase else { return }
      output += base[Int(starts[nextBase - 1])..<Int(starts[last])]
      nextBase = last + 1
    }

    var lastWasRemoved = false
    var lineStart = 0
    while lineStart < hunks.count {
      var lineEnd = lineStart
      while lineEnd < hunks.count, hunks[lineEnd] != 0x0A { lineEnd += 1 }
      let line = hunks[lineStart..<lineEnd]
      defer { lineStart = lineEnd + 1 }
      switch line.first {
      case UInt8(ascii: "@"):
        guard let header = PatchParser.parseHunkHeader(line) else { throw .unexpectedOutput(arguments: ["diff"]) }
        let oldLines = Hunk.lines(start: header.oldStart, count: header.oldCount)
        guard oldLines.lowerBound >= nextBase, oldLines.upperBound - 1 <= baseLineCount else {
          throw .unexpectedOutput(arguments: ["diff"])
        }
        copyBase(through: oldLines.lowerBound - 1)
        nextBase = oldLines.upperBound
        lastWasRemoved = false
      case UInt8(ascii: " "), UInt8(ascii: "+"):
        output += line.dropFirst()
        output.append(0x0A)
        lastWasRemoved = false
      case UInt8(ascii: "-"):
        lastWasRemoved = true
      case UInt8(ascii: "\\"):
        // "\ No newline at end of file" applies to the line before it.
        if !lastWasRemoved, output.last == 0x0A { output.removeLast() }
      default:
        output.append(0x0A)
      }
    }
    copyBase(through: baseLineCount)
    return output
  }
}

/// Git object ids computed in process, without writing anything.
public enum GitHash {
  /// The blob id git gives these bytes: SHA-1, or SHA-256 when `like` is a 64-character id.
  public static func blobID(_ bytes: some Collection<UInt8>, like format: ObjectID? = nil) -> ObjectID {
    objectID(type: "blob", bytes, like: format)
  }

  /// The id git gives an object of this type, such as `blob` or `tree`, with these bytes.
  public static func objectID(type: String, _ bytes: some Collection<UInt8>, like format: ObjectID? = nil) -> ObjectID {
    let header = Array("\(type) \(bytes.count)\0".utf8)
    let digest: [UInt8]
    if format?.rawValue.count == 64 {
      var hash = SHA256()
      hash.update(data: header)
      hash.update(data: Array(bytes))
      digest = Array(hash.finalize())
    } else {
      var hash = Insecure.SHA1()
      hash.update(data: header)
      hash.update(data: Array(bytes))
      digest = Array(hash.finalize())
    }
    return ObjectID(digest.map { String(format: "%02x", $0) }.joined())
  }
}

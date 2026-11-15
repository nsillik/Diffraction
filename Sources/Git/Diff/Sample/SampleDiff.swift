import CryptoKit
import Foundation

/// A small, real working-tree diff for previews and tests, built without running git.
///
/// It comes from a patch recorded in a real repository (``patch``) and the base version of each file
/// (``baseFiles``). New sides are rebuilt from the base plus the patch, as the Git module does.
///
/// It has a modified file with two hunks, a 1,100-line file with three hunks and long collapsed regions,
/// a rename with edits, an added file, a deleted file, an untracked file, a mode-only change, and a
/// binary file. Two entries git cannot produce from this repository are appended by hand, so every
/// notice appears: an untracked file over the size limit and a collapsed untracked directory.
public enum SampleDiff {
  public static let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(baseCommit), head: .workingTree)

  public static let untrackedPaths: Set<String> = ["Notes/todo.txt", "Exports/catalog.json"]

  public static var document: DiffDocument { built.document }

  /// The sample, continuing the generation and row ids of a previous document.
  public static func document(following previous: DiffDocument?) -> DiffDocument {
    guard let previous else { return document }
    var next = document
    let offset = previous.nextRowID.rawValue
    next.generation = previous.generation + 1
    for index in next.rows.indices { next.rows[index].id = RowID(next.rows[index].id.rawValue + offset) }
    next.nextRowID = RowID(next.nextRowID.rawValue + offset)
    return next
  }

  /// One side's text, rebuilt from the base plus the patch.
  public static func content(_ file: DiffFile, side: DiffSide) throws(DiffClientError) -> FileContent {
    guard let blob = file.side(side)?.blob, let content = built.contents[blob] else {
      throw .noContent(path: file.path, side: side)
    }
    return content
  }

  /// Every text side by blob id.
  public static var contents: [ObjectID: FileContent] { built.contents }

  /// Git's blob id for these bytes, in a SHA-1 repository.
  public static func blobID(_ bytes: [UInt8]) -> ObjectID {
    var hash = Insecure.SHA1()
    hash.update(data: Array("blob \(bytes.count)\0".utf8))
    hash.update(data: bytes)
    return ObjectID(hash.finalize().map { String(format: "%02x", $0) }.joined())
  }

  private static let built = build()

  private static func build() -> (document: DiffDocument, contents: [ObjectID: FileContent]) {
    var builder = DiffDocumentBuilder(comparison: comparison)
    var contents: [ObjectID: FileContent] = [:]

    func store(_ bytes: [UInt8]) -> FileContent {
      let content = FileContent(id: blobID(bytes), decoding: bytes)
      contents[content.id] = content
      return content
    }

    let files = FixturePatch.parse(patch).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    for file in files {
      let base = file.oldPath.flatMap { baseFiles[$0] }.map { store(Array($0.utf8)) }
      let status: ChangedFile.Status =
        if untrackedPaths.contains(file.path) {
          .untracked
        } else if let source = file.renamedFrom {
          .renamed(from: source, similarity: file.similarity)
        } else if file.oldPath == nil {
          .added
        } else if file.newPath == nil {
          .deleted
        } else {
          .modified
        }

      if file.isBinary {
        builder.appendFile(
          status: status,
          old: file.oldPath.map { FileSide(path: $0, mode: file.oldMode, blob: file.oldBlob) },
          new: file.newPath.map { FileSide(path: $0, mode: file.newMode, blob: file.newBlob) },
          content: .binary)
        continue
      }

      let rebuilt = file.newPath.map { _ in store(file.rebuildNewSide(from: base?.bytes ?? [])) }
      builder.appendTextFile(
        status: status,
        old: file.oldPath.map { FileSide(path: $0, mode: file.oldMode, blob: base?.id, lineCount: base?.lineCount ?? 0) },
        new: file.newPath.map { FileSide(path: $0, mode: file.newMode, blob: rebuilt?.id, lineCount: rebuilt?.lineCount ?? 0) },
        hunks: file.hunks.map(\.patchHunk))
    }

    builder.appendFile(
      status: .untracked, old: nil,
      new: FileSide(path: "Exports/catalog.json", mode: .regular, blob: nil),
      content: .tooLarge(byteCount: 14_680_064))
    builder.appendFile(
      status: .untracked, old: nil,
      new: FileSide(path: "Exports/images", mode: .directory, blob: nil),
      content: .untrackedDirectory(fileCount: 2_431, byteCount: 48_213_504))

    return (builder.build(), contents)
  }
}

/// Reads the sample's recorded patch. Only as much of git's format as the fixture uses.
///
/// This is not the Git module's patch parser. It keeps line text so the sample can rebuild new sides.
struct FixturePatch {
  var oldPath: String?
  var newPath: String?
  var renamedFrom: String?
  var similarity = 0
  var oldMode = FileMode.regular
  var newMode = FileMode.regular
  var oldBlob: ObjectID?
  var newBlob: ObjectID?
  var isBinary = false
  var hunks: [FixtureHunk] = []

  var path: String { newPath ?? oldPath ?? "" }

  struct FixtureHunk {
    var header: (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, heading: String)
    var lines: [(kind: DiffDocumentBuilder.PatchLine, text: Substring)] = []

    var patchHunk: DiffDocumentBuilder.PatchHunk {
      DiffDocumentBuilder.PatchHunk(
        oldStart: header.oldStart, oldCount: header.oldCount, newStart: header.newStart,
        newCount: header.newCount, heading: header.heading, lines: lines.map(\.kind))
    }
  }

  /// The new side: base lines outside hunks, plus each hunk's context and added lines.
  func rebuildNewSide(from base: [UInt8]) -> [UInt8] {
    let baseLines =
      base.isEmpty ? [] : base.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast(base.last == 0x0A ? 1 : 0)
    var output: [UInt8] = []
    var nextBase = 1
    func copyBase(through last: Int) {
      while nextBase <= last {
        output += baseLines[baseLines.startIndex + nextBase - 1]
        output.append(0x0A)
        nextBase += 1
      }
    }
    for hunk in hunks {
      let oldLines = Hunk.lines(start: hunk.header.oldStart, count: hunk.header.oldCount)
      copyBase(through: oldLines.lowerBound - 1)
      for line in hunk.lines where line.kind != .removed {
        output += Array(line.text.utf8)
        output.append(0x0A)
      }
      nextBase = oldLines.upperBound
    }
    copyBase(through: baseLines.count)
    return output
  }

  static func parse(_ patch: String) -> [FixturePatch] {
    var files: [FixturePatch] = []
    var lines = patch.split(separator: "\n", omittingEmptySubsequences: false)[...]
    if lines.last == "" { lines = lines.dropLast() }
    var remaining = (old: 0, new: 0)
    for line in lines {
      if remaining.old > 0 || remaining.new > 0 {
        // Context lines are blank here because the fixture's trailing spaces are stripped.
        let kind: DiffDocumentBuilder.PatchLine =
          switch line.first {
          case "-": .removed
          case "+": .added
          default: .context
          }
        if kind != .added { remaining.old -= 1 }
        if kind != .removed { remaining.new -= 1 }
        files[files.count - 1].hunks[files[files.count - 1].hunks.count - 1].lines.append((kind, line.dropFirst()))
        continue
      }
      if line.hasPrefix("diff --git ") {
        let paths = line.dropFirst("diff --git a/".count).components(separatedBy: " b/")
        files.append(FixturePatch(oldPath: paths[0], newPath: paths[1]))
        continue
      }
      let value = { (prefix: String) in String(line.dropFirst(prefix.count)) }
      if line.hasPrefix("new file mode ") {
        files[files.count - 1].oldPath = nil
        files[files.count - 1].newMode = FileMode(octal: value("new file mode ")) ?? .regular
      } else if line.hasPrefix("deleted file mode ") {
        files[files.count - 1].newPath = nil
        files[files.count - 1].oldMode = FileMode(octal: value("deleted file mode ")) ?? .regular
      } else if line.hasPrefix("old mode ") {
        files[files.count - 1].oldMode = FileMode(octal: value("old mode ")) ?? .regular
      } else if line.hasPrefix("new mode ") {
        files[files.count - 1].newMode = FileMode(octal: value("new mode ")) ?? .regular
      } else if line.hasPrefix("rename from ") {
        files[files.count - 1].renamedFrom = value("rename from ")
      } else if line.hasPrefix("similarity index ") {
        files[files.count - 1].similarity = Int(value("similarity index ").dropLast()) ?? 0
      } else if line.hasPrefix("index ") {
        let fields = value("index ").split(separator: " ")
        let ids = fields[0].components(separatedBy: "..").map(ObjectID.init)
        files[files.count - 1].oldBlob = ids[0].isNull ? nil : ids[0]
        files[files.count - 1].newBlob = ids[1].isNull ? nil : ids[1]
        if fields.count > 1, let mode = FileMode(octal: fields[1]) {
          files[files.count - 1].oldMode = mode
          files[files.count - 1].newMode = mode
        }
      } else if line.hasPrefix("Binary files ") {
        files[files.count - 1].isBinary = true
      } else if line.hasPrefix("@@ -") {
        let parts = line.split(separator: "@@", maxSplits: 2, omittingEmptySubsequences: false)
        let ranges = parts[1].split(separator: " ").map { range in
          let numbers = range.dropFirst().split(separator: ",").compactMap { Int($0) }
          return (numbers[0], numbers.count > 1 ? numbers[1] : 1)
        }
        let heading = parts.count > 2 ? String(parts[2].drop { $0 == " " }) : ""
        files[files.count - 1].hunks.append(
          FixtureHunk(header: (ranges[0].0, ranges[0].1, ranges[1].0, ranges[1].1, heading)))
        remaining = (ranges[0].1, ranges[1].1)
      }
    }
    return files
  }
}

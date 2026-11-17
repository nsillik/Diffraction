import Foundation
import Git
import Synchronization

/// A generated multi-file diff with full file content, for measuring the diff view at scale.
///
/// It follows the shape of the diff-view spike's synthetic diffs: files of 20 to 5,000 diff lines, hunks
/// with three lines of context, collapsed gaps between them, and some added files. The text is Swift-like
/// so the preview highlighter colours it. With `longLines`, it is one file of 2,000 to 20,000 character
/// lines plus three lines of 200,000 characters. With `similarEdits`, each added line paired with a
/// removed one is a small edit of it, so every pair has word-level highlights. The same arguments always
/// give the same diff.
nonisolated struct SyntheticDiff: Sendable {
  let lines: Int
  let longLines: Bool
  var similarEdits = false

  var client: DiffClient {
    let built: @Sendable () -> Built = { [lines, longLines, similarEdits] in
      Self.build(lines: lines, longLines: longLines, similarEdits: similarEdits)
    }
    return DiffClient(
      document: { _, _, following in built().document(following: following) },
      content: { _, request in
        guard let blob = request.file.side(request.side)?.blob, let content = built().contents[blob] else {
          throw DiffClientError.noContent(path: request.file.path, side: request.side)
        }
        return content
      })
  }

  struct Built: Sendable {
    var files: [File]
    var contents: [ObjectID: FileContent]

    struct File: Sendable {
      var status: ChangedFile.Status
      var old: FileSide?
      var new: FileSide?
      var hunks: [DiffDocumentBuilder.PatchHunk]
    }

    /// The document, continuing the generation and row ids of the window's previous one.
    func document(following previous: DiffDocument?) -> DiffDocument {
      var builder = DiffDocumentBuilder(
        comparison: SyntheticDiff.comparison, generation: previous.map { $0.generation + 1 } ?? 0,
        firstRowID: previous?.nextRowID ?? RowID(0))
      for file in files {
        builder.appendTextFile(status: file.status, old: file.old, new: file.new, hunks: file.hunks)
      }
      return builder.build()
    }
  }

  static let comparison = ResolvedComparison(
    comparison: .workingTree, base: .commit(ObjectID(String(repeating: "0", count: 40))), head: .workingTree)

  private static let cache = Mutex<[String: Built]>([:])

  static func build(lines: Int, longLines: Bool, similarEdits: Bool = false) -> Built {
    let key = "\(lines)-\(longLines)-\(similarEdits)"
    if let built = cache.withLock({ $0[key] }) { return built }
    let built = generate(lines: lines, longLines: longLines, similarEdits: similarEdits)
    cache.withLock { $0[key] = built }
    return built
  }

  private static func generate(lines target: Int, longLines: Bool, similarEdits: Bool) -> Built {
    var random = SplitMix64(seed: 7)
    var files: [Built.File] = []
    var contents: [ObjectID: FileContent] = [:]
    var nextBlob: UInt64 = 1
    func store(_ lines: [String]) -> FileContent {
      let bytes = Array(lines.map { $0 + "\n" }.joined().utf8)
      let id = ObjectID(String(format: "%040llx", nextBlob))
      nextBlob += 1
      let content = FileContent(id: id, utf8: bytes)
      contents[id] = content
      return content
    }

    var total = 0
    var fileNumber = 0
    while total < target {
      let remaining = target - total
      let size = longLines ? remaining : min(remaining, max(20, Int(exp(random.double(in: log(20)...log(5_000))))))
      let isAdded = !longLines && fileNumber % 15 == 7
      let path =
        longLines ? "Sources/Generated/minified.swift" : "Sources/Module\(fileNumber / 10)/File\(fileNumber).swift"
      var file = GeneratedFile(random: random, long: longLines, similarEdits: similarEdits)
      if isAdded {
        file.appendAdded(size)
      } else {
        // Long lines keep their gaps short, or the unchanged text alone would run to hundreds of megabytes.
        file.appendGap(Int(random.next() % (longLines ? 3 : 40)))
        while file.diffLines < size {
          file.appendHunk()
          file.appendGap(longLines ? Int(file.random.next() % 3) : 10 + Int(file.random.next() % 190))
        }
      }
      random = file.random
      let new = store(file.new)
      if isAdded {
        files.append(
          Built.File(
            status: .added, old: nil,
            new: FileSide(path: path, mode: .regular, blob: new.id, lineCount: new.lineCount), hunks: file.hunks))
      } else {
        let old = store(file.old)
        files.append(
          Built.File(
            status: .modified, old: FileSide(path: path, mode: .regular, blob: old.id, lineCount: old.lineCount),
            new: FileSide(path: path, mode: .regular, blob: new.id, lineCount: new.lineCount), hunks: file.hunks))
      }
      total += file.diffLines
      fileNumber += 1
    }
    return Built(files: files, contents: contents)
  }
}

/// One generated file: both versions and the hunks between them.
private nonisolated struct GeneratedFile {
  var random: SplitMix64
  let long: Bool
  var similarEdits = false
  var old: [String] = []
  var new: [String] = []
  var hunks: [DiffDocumentBuilder.PatchHunk] = []
  /// Context and change rows so far.
  var diffLines = 0
  private var serial = 0

  init(random: SplitMix64, long: Bool, similarEdits: Bool = false) {
    self.random = random
    self.long = long
    self.similarEdits = similarEdits
  }

  mutating func appendGap(_ count: Int) {
    for _ in 0..<count {
      let line = makeLine()
      old.append(line)
      new.append(line)
    }
  }

  mutating func appendAdded(_ count: Int) {
    for _ in 0..<count { new.append(makeLine()) }
    hunks.append(
      DiffDocumentBuilder.PatchHunk(
        oldStart: 0, oldCount: 0, newStart: 1, newCount: count, lines: Array(repeating: .added, count: count)))
    diffLines += count
  }

  mutating func appendHunk() {
    let oldStart = old.count + 1
    let newStart = new.count + 1
    var kinds: [DiffDocumentBuilder.PatchLine] = []
    func context(_ count: Int) {
      for _ in 0..<count {
        let line = makeLine()
        old.append(line)
        new.append(line)
        kinds.append(.context)
        diffLines += 1
      }
    }
    context(3)
    let changes = 1 + Int(random.next() % 3)
    for change in 0..<changes {
      var removed = Int(random.next() % 7)
      let added = Int(random.next() % 7)
      if removed == 0 && added == 0 { removed = 1 }
      let firstRemoved = old.count
      for _ in 0..<removed {
        old.append(makeLine())
        kinds.append(.removed)
      }
      for index in 0..<added {
        new.append(similarEdits && index < removed ? Self.edit(old[firstRemoved + index]) : makeLine())
        kinds.append(.added)
      }
      diffLines += max(removed, added)
      context(change == changes - 1 ? 3 : 1 + Int(random.next() % 4))
    }
    hunks.append(
      DiffDocumentBuilder.PatchHunk(
        oldStart: oldStart, oldCount: old.count - oldStart + 1, newStart: newStart, newCount: new.count - newStart + 1,
        lines: kinds))
  }

  /// A small edit of a line: its last number changed, or a word added when it has none.
  static func edit(_ line: String) -> String {
    guard let digits = line.range(of: "[0-9]+", options: [.regularExpression, .backwards]) else {
      return line.isEmpty ? "// added" : line + " // edited"
    }
    return line.replacingCharacters(in: digits, with: String(Int(line[digits]).map { $0 &* 7 &+ 3 } ?? 1))
  }

  private mutating func makeLine() -> String {
    serial += 1
    let n = serial
    let k = Int(random.next() % 1_000)
    if long {
      let length = n % 333 == 0 ? 200_000 : 2_000 + Int(random.next() % 18_000)
      var line = ""
      line.reserveCapacity(length + 40)
      while line.utf8.count < length {
        line += "let v\(n)_\(line.utf8.count)=items.map{$0.price*\(k)}.reduce(0,+);"
      }
      return line
    }
    let indent = String(repeating: "  ", count: Int(random.next() % 4))
    switch random.next() % 8 {
    case 0: return "\(indent)let value\(n) = items.map { $0.price * \(k) }.reduce(0, +)"
    case 1: return "\(indent)// Adjusts the running total for discount \(n) before tax is applied."
    case 2: return "\(indent)func compute\(n)(_ input: Int, scale: Double = \(k).5) -> Int {"
    case 3: return "\(indent)return input + \(k)"
    case 4: return "\(indent)}"
    case 5: return "\(indent)if count > \(k) { total += \"label \(n)\".count }"
    case 6: return ""
    default: return "\(indent)var cache\(n): [String: Int] = [\"key\": \(k), \"other\": \(n)]"
    }
  }
}

/// A small, fast, seedable random number generator.
nonisolated struct SplitMix64: RandomNumberGenerator, Sendable {
  private var state: UInt64

  init(seed: UInt64) {
    state = seed
  }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  mutating func double(in range: ClosedRange<Double>) -> Double {
    range.lowerBound + Double(next() >> 11) / Double(1 << 53) * (range.upperBound - range.lowerBound)
  }
}

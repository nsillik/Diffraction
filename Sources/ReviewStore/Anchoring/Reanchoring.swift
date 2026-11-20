import Foundation
import Git

/// Where a line comment sits in the current version of its file, and how it got there.
public struct LineAnchor: Hashable, Sendable {
  public var status: AnchorStatus
  /// The lines in the current version. Nil when the comment is outdated.
  public var lines: ClosedRange<Int>?
  /// For an outdated comment, the last current line before where its lines were, or 0. A composer that goes
  /// outdated stays here.
  public var deletionSite: Int?
  /// The file the lines moved to, when rule 5 found them in another changed file. Nil means the comment's own.
  public var path: String?

  public init(status: AnchorStatus, lines: ClosedRange<Int>?, deletionSite: Int? = nil, path: String? = nil) {
    self.status = status
    self.lines = lines
    self.deletionSite = deletionSite
    self.path = path
  }

  public static func outdated(after line: Int) -> LineAnchor { LineAnchor(status: .outdated, lines: nil, deletionSite: line) }
}

/// How a comment's lines relate to the code now. A status other than current is always shown.
public enum AnchorStatus: String, Hashable, Sendable, CaseIterable {
  /// Every line is still there, ignoring whitespace, wherever it moved.
  case current
  /// The exact block now sits elsewhere in the file, or in another changed file.
  case moved
  /// Some of the lines were edited, or lines were inserted among them.
  case changed
  /// The lines are gone. The comment leaves the diff and stays in the inspector.
  case outdated
}

/// Re-anchors line comments (see docs/agentic-features.md, "Re-anchoring").
///
/// Every comment is re-anchored from the file version stored with it, never from the previous refresh, so a
/// comment outdated by a temporary deletion returns when the code returns. The rules apply in order, and
/// the first match wins:
///
/// | # | Condition | Status |
/// |---|---|---|
/// | 0 | The same content as the stored version | current |
/// | 1 | Every line survives, ignoring whitespace | current; moved if they now lie apart and the exact block is elsewhere; otherwise changed |
/// | 2 | The exact block, at least 20 identifier characters and unique in the stored version, appears once elsewhere | moved |
/// | 3 | A significant line, at least 3 identifier characters and unique in the stored version, survives | changed, over every surviving line |
/// | 4 | Every line was replaced in place, by at most 4 × lines + 8 lines, whose significant lines are similar, a mean Dice bigram similarity of 0.5 | changed, over the best-matching lines |
/// | 5 | The block, at least 40 identifier characters, appears once in exactly one other changed file, ignoring whitespace, and was not already in that file's base | moved, to that file |
/// | 6 | Otherwise | outdated |
///
/// Rule 5 needs the other changed files, so ``Context/anchor(lines:elsewhere:)`` takes them. A caller loads
/// them only when ``Context/mightHaveMovedElsewhere(lines:)`` says the comment needs them.
public enum Reanchoring {
  /// A changed file that rule 5 searches for a block moved out of the comment's file.
  ///
  /// Its lines are squeezed of whitespace once, when it is made, so a pass that tries rule 5 for several
  /// comments squeezes each file once, not once per comment (issue #27). Make one per pass and share it.
  public struct OtherFile: Sendable {
    public let path: String
    /// The file's text on the comment's side now.
    public let current: FileContent
    /// The file's base text, if it has one. A block that was already there was not moved there.
    public let base: FileContent?
    let squeezedCurrent: [[UInt8]]
    let squeezedBase: [[UInt8]]?

    public init(path: String, current: FileContent, base: FileContent?) {
      self.path = path
      self.current = current
      self.base = base
      squeezedCurrent = Reanchoring.squeezedLines(of: current)
      squeezedBase = base.map(Reanchoring.squeezedLines(of:))
    }
  }

  /// A changed file's lines with whitespace squeezed out, hashed, for ruling a file out of rule 5 cheaply.
  ///
  /// A block can only be in a file that has every one of its lines, so a file whose hashes lack one of them
  /// need not be read in full or squeezed (issue #62). Hashes can collide, which only lets a file through to
  /// the full comparison. It holds a few bytes per distinct line, so a pass can keep one for every file.
  public struct LineHashes: Sendable {
    let hashes: Set<UInt64>

    public init(_ content: FileContent) {
      var hashes = Set<UInt64>(minimumCapacity: content.lineCount)
      for line in stride(from: 1, through: content.lineCount, by: 1) {
        hashes.insert(Reanchoring.squeezedHash(content.lineBytes(line)))
      }
      self.hashes = hashes
    }

    /// Whether the file has every line of a block, given as ``Reanchoring/squeezedHashes(of:lines:)``.
    public func mightContain(_ block: [UInt64]) -> Bool {
      block.allSatisfy { hashes.contains($0) }
    }

    /// About how much memory the hashes take.
    public var memoryBytes: Int { hashes.capacity * 9 + 64 }
  }

  /// The hashes of a block's lines with whitespace squeezed out, for ``LineHashes/mightContain(_:)``.
  public static func squeezedHashes(of content: FileContent, lines: ClosedRange<Int>) -> [UInt64] {
    guard lines.lowerBound >= 1, lines.upperBound <= content.lineCount else { return [] }
    return lines.map { squeezedHash(content.lineBytes($0)) }
  }

  /// FNV-1a over a line's bytes other than spaces, tabs, and carriage returns, as ``squeezed(_:)`` keeps them.
  static func squeezedHash(_ line: ArraySlice<UInt8>) -> UInt64 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    line.withUnsafeBufferPointer { bytes in
      for byte in bytes where byte != 0x20 && byte != 0x09 && byte != 0x0D {
        hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
      }
    }
    return hash
  }

  /// Rule 4: the most replacement lines, as a multiple of the comment's lines, plus a constant.
  static let replacementLimit = (factor: 4, extra: 8)
  /// Rule 4: the mean similarity the comment's significant lines need to their best replacement lines.
  static let replacementSimilarity = 0.5
  /// Rule 5: the identifier characters a block needs to be followed to another file, as `git blame -C`.
  static let otherFileIdentifierCharacters = 40

  /// Where `lines` of `original` sit in `current`. A file that is gone, `current` nil, outdates the comment.
  ///
  /// To place several comments written against the same version, make one ``Context`` and ask it for each,
  /// so the line map and line counts are built once.
  public static func anchor(lines: ClosedRange<Int>, in original: FileContent, to current: FileContent?) -> LineAnchor {
    Context(original: original, current: current).anchor(lines: lines)
  }

  /// One stored version against one current text. It builds the line map, and the line counts the rules
  /// need, once, however many comments it places. It is not thread-safe; use it from one task.
  public final class Context {
    public let original: FileContent
    public let current: FileContent?
    private lazy var map: LineMap? = current.map { LineMap(from: original, to: $0) }
    private lazy var originalCounts: [ArraySlice<UInt8>: Int] = Reanchoring.counts(of: original)
    private lazy var originalStarts: [ArraySlice<UInt8>: [Int]] = Reanchoring.starts(of: original)
    private lazy var currentStarts: [ArraySlice<UInt8>: [Int]] = current.map(Reanchoring.starts(of:)) ?? [:]

    public init(original: FileContent, current: FileContent?) {
      self.original = original
      self.current = current
    }

    /// Rules 0 to 6, with rule 5 searching `elsewhere`, the side's other changed files. The comment's own file
    /// is left out of the search, and a file that is gone, `current` nil, can only move elsewhere.
    public func anchor(lines: ClosedRange<Int>, elsewhere: [OtherFile], path: String? = nil) -> LineAnchor {
      let here = anchor(lines: lines)
      guard here.status == .outdated, mightHaveMovedElsewhere(lines: lines) else { return here }
      return movedElsewhere(lines, files: elsewhere.filter { $0.path != path }) ?? here
    }

    /// Whether rule 5 could apply: the block carries enough information to be followed to another file.
    public func mightHaveMovedElsewhere(lines: ClosedRange<Int>) -> Bool {
      guard lines.lowerBound >= 1, lines.upperBound <= original.lineCount else { return false }
      return Reanchoring.identifierCharacters(lines.map { original.lineBytes($0) })
        >= Reanchoring.otherFileIdentifierCharacters
    }

    /// Rules 0 to 4 and 6, within the comment's own file.
    public func anchor(lines: ClosedRange<Int>) -> LineAnchor {
      guard let current, let map else { return .outdated(after: 0) }
      guard lines.lowerBound >= 1, lines.upperBound <= original.lineCount else { return .outdated(after: 0) }
      // Rule 0.
      if original.id == current.id { return LineAnchor(status: .current, lines: lines) }

      let destinations = lines.map { map.destination(of: $0) }

      // Rule 1. Lines that all survive but now lie apart were usually moved, and an exact copy of the block
      // elsewhere says so more surely than repeated lines such as `}` aligned to their twins.
      let survivors = destinations.compactMap(\.line)
      if survivors.count == lines.count, let first = survivors.min(), let last = survivors.max() {
        let span = first...last
        if span.count == lines.count { return LineAnchor(status: .current, lines: span) }
        if let moved = uniqueBlock(lines) { return LineAnchor(status: .moved, lines: moved) }
        return LineAnchor(status: .changed, lines: span)
      }

      // Rule 2.
      if let moved = uniqueBlock(lines) {
        return LineAnchor(status: .moved, lines: moved)
      }

      // Rule 3. It needs one significant, unique survivor, then spans every surviving line.
      let keeps = zip(lines, destinations).contains { line, destination in
        destination.line != nil && Reanchoring.isSignificant(line, in: original) && isUnique(line)
      }
      if keeps, let first = survivors.min(), let last = survivors.max() {
        return LineAnchor(status: .changed, lines: first...last)
      }

      // Rule 4.
      if let replaced = similarReplacement(lines, destinations: destinations, in: current) {
        return LineAnchor(status: .changed, lines: replaced)
      }

      // Rule 6. Rule 5 needs the other files, so ``anchor(lines:elsewhere:path:)`` applies it after this.
      return .outdated(after: deletionSite(of: destinations))
    }

    /// Rule 4: lines replaced in place by similar ones, such as each line edited. The comment follows the
    /// replacement lines its own lines resemble most.
    func similarReplacement(
      _ lines: ClosedRange<Int>, destinations: [LineMap.Destination], in current: FileContent
    ) -> ClosedRange<Int>? {
      var low = Int.max
      var high = Int.min
      for destination in destinations {
        if case let .replaced(_, gap) = destination {
          low = min(low, gap.lowerBound)
          high = max(high, gap.upperBound)
        }
      }
      guard low <= high, low >= 1, high <= current.lineCount,
        high - low + 1 <= Reanchoring.replacementLimit.factor * lines.count + Reanchoring.replacementLimit.extra
      else { return nil }
      let candidates = (low...high).map { ($0, Reanchoring.squeezed(current.lineBytes($0))) }
      var total = 0.0
      var counted = 0
      var matchedLow = Int.max
      var matchedHigh = Int.min
      for line in lines where Reanchoring.isSignificant(line, in: original) {
        let quoted = Reanchoring.squeezed(original.lineBytes(line))
        var best = 0.0
        var at = low
        for (number, text) in candidates {
          let similarity = Reanchoring.dice(quoted, text)
          if similarity > best {
            best = similarity
            at = number
          }
        }
        total += best
        counted += 1
        if best >= Reanchoring.replacementSimilarity {
          matchedLow = min(matchedLow, at)
          matchedHigh = max(matchedHigh, at)
        }
      }
      guard counted > 0, total / Double(counted) >= Reanchoring.replacementSimilarity, matchedLow <= matchedHigh else {
        return nil
      }
      return matchedLow...matchedHigh
    }

    /// Rule 5: the block, ignoring whitespace, found once in exactly one other changed file, and not already in
    /// that file's base. Any doubt, such as two files or a copy that was already there, finds nothing.
    func movedElsewhere(_ lines: ClosedRange<Int>, files: [OtherFile]) -> LineAnchor? {
      let block = lines.map { Reanchoring.squeezed(original.lineBytes($0)) }
      var found: (path: String, start: Int)?
      for file in files {
        let starts = Reanchoring.occurrences(of: block, in: file.squeezedCurrent, limit: 2)
        guard !starts.isEmpty else { continue }
        if let base = file.squeezedBase, !Reanchoring.occurrences(of: block, in: base, limit: 1).isEmpty { return nil }
        guard starts.count == 1, found == nil else { return nil }
        found = (file.path, starts[0])
      }
      guard let found else { return nil }
      return LineAnchor(status: .moved, lines: found.start...(found.start + lines.count - 1), path: found.path)
    }

    /// The block's place in `current`, if it is information-bearing, unique in `original`, and appears
    /// exactly once in `current`.
    func uniqueBlock(_ lines: ClosedRange<Int>) -> ClosedRange<Int>? {
      guard let current else { return nil }
      let block = lines.map { original.lineBytes($0) }
      let inOriginal = (originalStarts[block[0]] ?? []).count { Reanchoring.blockMatches(block, at: $0, in: original) }
      guard Reanchoring.identifierCharacters(block) >= 20, inOriginal == 1 else { return nil }
      var found: [Int] = []
      for start in currentStarts[block[0]] ?? [] where Reanchoring.blockMatches(block, at: start, in: current) {
        found.append(start)
        if found.count > 1 { return nil }
      }
      guard let start = found.first else { return nil }
      return start...(start + lines.count - 1)
    }

    /// A line that repeats in the stored version can be "kept" by aligning it with its twin, so only unique
    /// lines count toward partial survival.
    func isUnique(_ line: Int) -> Bool {
      originalCounts[original.lineBytes(line)] == 1
    }
  }

  // MARK: Helpers

  /// A line without spaces, tabs, or carriage returns, for comparisons that ignore whitespace.
  static func squeezed(_ line: ArraySlice<UInt8>) -> [UInt8] {
    line.filter { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }
  }

  /// The Dice coefficient over byte bigrams: twice the shared bigrams over the total.
  static func dice(_ a: [UInt8], _ b: [UInt8]) -> Double {
    if a.isEmpty && b.isEmpty { return 1 }
    if a.count < 2 || b.count < 2 { return a == b ? 1 : 0 }
    var bigrams: [UInt16: Int] = [:]
    for index in 0..<(a.count - 1) { bigrams[UInt16(a[index]) << 8 | UInt16(a[index + 1]), default: 0] += 1 }
    var shared = 0
    for index in 0..<(b.count - 1) {
      let bigram = UInt16(b[index]) << 8 | UInt16(b[index + 1])
      if let count = bigrams[bigram], count > 0 {
        bigrams[bigram] = count - 1
        shared += 1
      }
    }
    return 2 * Double(shared) / Double(a.count - 1 + b.count - 1)
  }

  /// A file's lines with whitespace squeezed out, for comparing blocks ignoring whitespace.
  static func squeezedLines(of content: FileContent) -> [[UInt8]] {
    content.lineCount == 0 ? [] : (1...content.lineCount).map { squeezed(content.lineBytes($0)) }
  }

  /// Where a block of squeezed lines starts in a file's squeezed lines, up to `limit` places.
  static func occurrences(of block: [[UInt8]], in lines: [[UInt8]], limit: Int) -> [Int] {
    guard !block.isEmpty, block.count <= lines.count else { return [] }
    var starts: [Int] = []
    for start in 0...(lines.count - block.count) where lines[start] == block[0] {
      if block.indices.allSatisfy({ lines[start + $0] == block[$0] }) {
        starts.append(start + 1)
        if starts.count >= limit { break }
      }
    }
    return starts
  }

  static func counts(of content: FileContent) -> [ArraySlice<UInt8>: Int] {
    var counts: [ArraySlice<UInt8>: Int] = [:]
    for line in stride(from: 1, through: content.lineCount, by: 1) { counts[content.lineBytes(line), default: 0] += 1 }
    return counts
  }

  static func starts(of content: FileContent) -> [ArraySlice<UInt8>: [Int]] {
    var starts: [ArraySlice<UInt8>: [Int]] = [:]
    for line in stride(from: 1, through: content.lineCount, by: 1) { starts[content.lineBytes(line), default: []].append(line) }
    return starts
  }

  static func blockMatches(_ block: [ArraySlice<UInt8>], at start: Int, in content: FileContent) -> Bool {
    guard start >= 1, start + block.count - 1 <= content.lineCount else { return false }
    return block.indices.allSatisfy { content.lineBytes(start + $0).elementsEqual(block[$0]) }
  }

  /// A line counts toward partial survival only if it carries information: at least 3 identifier
  /// characters, so a lone `}` or blank line never keeps a comment in place.
  static func isSignificant(_ line: Int, in content: FileContent) -> Bool {
    identifierCharacters([content.lineBytes(line)]) >= 3
  }

  static func isUnique(_ line: Int, in content: FileContent) -> Bool {
    counts(of: content)[content.lineBytes(line)] == 1
  }

  /// Letters, digits, and underscores, as git blame counts them for moved code.
  static func identifierCharacters(_ lines: [ArraySlice<UInt8>]) -> Int {
    lines.reduce(0) { total, line in
      total + line.count { byte in
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F
          || byte >= 0x80
      }
    }
  }

  /// The last surviving current line before the comment's first line, where its code was.
  static func deletionSite(of destinations: [LineMap.Destination]) -> Int {
    switch destinations.first {
    case let .deleted(after)?: after
    case let .replaced(guess, gap)?: max(0, min(guess, gap.lowerBound) - 1)
    case let .exact(line)?, let .whitespace(line)?: line
    case nil: 0
    }
  }
}

extension DiffDocument {
  /// The file a comment on `path` and `side` refers to now: the file at that path, or else the file git paired
  /// with it as a rename. On the new side, a file renamed from `path`; on the old side, the file whose base
  /// path is `path`. A comment follows its file through a rename (see docs/agentic-features.md, "Re-anchoring").
  public func fileIndex(following path: String, side: DiffSide) -> Int? {
    if let index = files.firstIndex(where: { $0.path == path }) { return index }
    switch side {
    case .new:
      return files.firstIndex { file in
        if case .renamed = file.status { return file.sourcePath == path }
        return false
      }
    case .old:
      return files.firstIndex { $0.old?.path == path }
    }
  }
}

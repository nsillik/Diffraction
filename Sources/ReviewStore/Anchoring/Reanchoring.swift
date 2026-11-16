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

  public init(status: AnchorStatus, lines: ClosedRange<Int>?, deletionSite: Int? = nil) {
    self.status = status
    self.lines = lines
    self.deletionSite = deletionSite
  }

  public static func outdated(after line: Int) -> LineAnchor { LineAnchor(status: .outdated, lines: nil, deletionSite: line) }
}

/// How a comment's lines relate to the code now. A status other than current is always shown.
public enum AnchorStatus: String, Hashable, Sendable, CaseIterable {
  /// Every line is still there, ignoring whitespace, wherever it moved.
  case current
  /// The exact block now sits elsewhere in the file.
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
/// | 6 | Otherwise | outdated |
///
/// Rules 4 (similar replacement lines) and 5 (a block moved to another file) arrive in milestone 3, and slot
/// in before rule 6.
public enum Reanchoring {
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

      // Rule 6.
      return .outdated(after: deletionSite(of: destinations))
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

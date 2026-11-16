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
  public static func anchor(lines: ClosedRange<Int>, in original: FileContent, to current: FileContent?) -> LineAnchor {
    guard let current else { return .outdated(after: 0) }
    guard lines.lowerBound >= 1, lines.upperBound <= original.lineCount else { return .outdated(after: 0) }
    // Rule 0.
    if original.id == current.id { return LineAnchor(status: .current, lines: lines) }

    let map = LineMap(from: original, to: current)
    let destinations = lines.map { map.destination(of: $0) }

    // Rule 1. Lines that all survive but now lie apart were usually moved, and an exact copy of the block
    // elsewhere says so more surely than repeated lines such as `}` aligned to their twins.
    let survivors = destinations.compactMap(\.line)
    if survivors.count == lines.count, let first = survivors.min(), let last = survivors.max() {
      let span = first...last
      if span.count == lines.count { return LineAnchor(status: .current, lines: span) }
      if let moved = uniqueBlock(lines, of: original, in: current) { return LineAnchor(status: .moved, lines: moved) }
      return LineAnchor(status: .changed, lines: span)
    }

    // Rule 2.
    if let moved = uniqueBlock(lines, of: original, in: current) {
      return LineAnchor(status: .moved, lines: moved)
    }

    // Rule 3. It needs one significant, unique survivor, then spans every surviving line.
    let keeps = zip(lines, destinations).contains { line, destination in
      destination.line != nil && isSignificant(line, in: original) && isUnique(line, in: original)
    }
    if keeps, let first = survivors.min(), let last = survivors.max() {
      return LineAnchor(status: .changed, lines: first...last)
    }

    // Rule 6.
    return .outdated(after: deletionSite(of: destinations))
  }

  // MARK: Rules

  /// The block's place in `current`, if it is information-bearing, unique in `original`, and appears exactly
  /// once in `current`.
  static func uniqueBlock(_ lines: ClosedRange<Int>, of original: FileContent, in current: FileContent)
    -> ClosedRange<Int>?
  {
    let block = lines.map { original.lineBytes($0, keepingCarriageReturn: false) }
    guard identifierCharacters(block) >= 20, occurrences(of: block, in: original, limit: 2).count == 1 else {
      return nil
    }
    let found = occurrences(of: block, in: current, limit: 2)
    guard found.count == 1, let start = found.first else { return nil }
    return start...(start + lines.count - 1)
  }

  /// The first lines where `block` starts in `content`, up to `limit` of them.
  static func occurrences(of block: [ArraySlice<UInt8>], in content: FileContent, limit: Int) -> [Int] {
    guard let first = block.first, content.lineCount >= block.count else { return [] }
    var starts: [Int] = []
    for start in stride(from: 1, through: content.lineCount - block.count + 1, by: 1)
    where content.lineBytes(start).elementsEqual(first) {
      let matches = block.indices.allSatisfy { content.lineBytes(start + $0).elementsEqual(block[$0]) }
      if matches {
        starts.append(start)
        if starts.count >= limit { break }
      }
    }
    return starts
  }

  /// A line counts toward partial survival only if it carries information: at least 3 identifier
  /// characters, so a lone `}` or blank line never keeps a comment in place.
  static func isSignificant(_ line: Int, in content: FileContent) -> Bool {
    identifierCharacters([content.lineBytes(line)]) >= 3
  }

  /// A line that repeats in the stored version can be "kept" by aligning it with its twin, so only unique
  /// lines count toward partial survival.
  static func isUnique(_ line: Int, in content: FileContent) -> Bool {
    let bytes = content.lineBytes(line)
    var count = 0
    for other in stride(from: 1, through: content.lineCount, by: 1) where content.lineBytes(other).elementsEqual(bytes) {
      count += 1
      if count > 1 { return false }
    }
    return true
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

import Foundation

/// Which words changed between a removed line and the added line paired with it (see docs/tech-stack.md,
/// "Word-level highlights").
///
/// A line splits into tokens: runs of letters, digits, and underscores; runs of spaces and tabs; and single
/// characters of anything else. The token sequences are compared with a longest common subsequence, and
/// tokens outside it changed. Changed tokens separated only by whitespace merge into one range, so a
/// changed phrase reads as one highlight. Ranges are UTF-16 offsets, as the view draws them.
nonisolated enum WordDiff {
  /// Lines longer than this, in UTF-16 units, get no word highlights. The view chunks them anyway, and
  /// comparing them costs more than it shows.
  static let maximumLineLength = 1_000
  /// The comparison table's size limit, in token pairs, which bounds the cost of one pair of lines.
  static let maximumComparisons = 160_000
  /// A pair of lines that shares less than this share of its non-whitespace text gets no word highlights:
  /// nearly everything changed, and highlighting it all adds nothing to the line's own tint.
  static let minimumSimilarity = 0.3

  struct Changes: Hashable, Sendable {
    var old: [Range<Int>]
    var new: [Range<Int>]
  }

  /// The changed ranges of each line, or nil when the pair gets no word highlights.
  static func changes(old: String, new: String, ignoringWhitespace: Bool) -> Changes? {
    let oldUnits = Array(old.utf16)
    let newUnits = Array(new.utf16)
    guard oldUnits.count <= maximumLineLength, newUnits.count <= maximumLineLength, oldUnits != newUnits else {
      return nil
    }
    var oldTokens = tokens(oldUnits)
    var newTokens = tokens(newUnits)
    if ignoringWhitespace {
      oldTokens.removeAll(where: \.isWhitespace)
      newTokens.removeAll(where: \.isWhitespace)
    }
    guard let (oldKept, newKept) = common(oldTokens, oldUnits, newTokens, newUnits) else { return nil }

    // Similarity of the non-whitespace text.
    func units(_ tokens: [Token], kept: [Bool]?) -> Int {
      tokens.indices.reduce(0) { total, index in
        tokens[index].isWhitespace || (kept.map { !$0[index] } ?? false) ? total : total + tokens[index].range.count
      }
    }
    let shared = units(oldTokens, kept: oldKept)
    let longest = max(units(oldTokens, kept: nil), units(newTokens, kept: nil))
    guard longest > 0, Double(shared) / Double(longest) >= minimumSimilarity else { return nil }

    let changes = Changes(
      old: ranges(oldTokens, kept: oldKept, units: oldUnits), new: ranges(newTokens, kept: newKept, units: newUnits))
    return changes.old.isEmpty && changes.new.isEmpty ? nil : changes
  }

  struct Token {
    var range: Range<Int>
    var isWhitespace: Bool
  }

  enum Kind {
    case word
    case space
    case other
  }

  static func kind(_ unit: UInt16) -> Kind {
    switch unit {
    case 0x20, 0x09: return .space
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return .word
    case 0..<0x80: return .other
    // Letters outside ASCII, and both halves of surrogate pairs, count as word characters.
    default:
      if (0xD800...0xDFFF).contains(unit) { return .word }
      return Unicode.Scalar(unit).map { CharacterSet.alphanumerics.contains($0) } == true ? .word : .other
    }
  }

  static func tokens(_ units: [UInt16]) -> [Token] {
    var tokens: [Token] = []
    var index = 0
    while index < units.count {
      let kind = kind(units[index])
      var end = index + 1
      if kind != .other {
        while end < units.count, self.kind(units[end]) == kind { end += 1 }
      }
      tokens.append(Token(range: index..<end, isWhitespace: kind == .space))
      index = end
    }
    return tokens
  }

  /// Which tokens of each line are in a longest common subsequence, or nil when the lines are too long to
  /// compare.
  static func common(
    _ old: [Token], _ oldUnits: [UInt16], _ new: [Token], _ newUnits: [UInt16]
  ) -> ([Bool], [Bool])? {
    func equal(_ a: Int, _ b: Int) -> Bool {
      let left = old[a].range
      let right = new[b].range
      return left.count == right.count && oldUnits[left].elementsEqual(newUnits[right])
    }
    var oldKept = [Bool](repeating: false, count: old.count)
    var newKept = [Bool](repeating: false, count: new.count)
    // The common prefix and suffix need no table.
    var prefix = 0
    while prefix < old.count, prefix < new.count, equal(prefix, prefix) {
      oldKept[prefix] = true
      newKept[prefix] = true
      prefix += 1
    }
    var suffix = 0
    while suffix < old.count - prefix, suffix < new.count - prefix, equal(old.count - 1 - suffix, new.count - 1 - suffix) {
      oldKept[old.count - 1 - suffix] = true
      newKept[new.count - 1 - suffix] = true
      suffix += 1
    }
    let oldMiddle = prefix..<(old.count - suffix)
    let newMiddle = prefix..<(new.count - suffix)
    guard !oldMiddle.isEmpty, !newMiddle.isEmpty else { return (oldKept, newKept) }
    let rows = oldMiddle.count
    let columns = newMiddle.count
    guard rows * columns <= maximumComparisons else { return nil }

    // lengths[i][j]: the longest common subsequence of old[i...] and new[j...], within the middles.
    var lengths = [UInt16](repeating: 0, count: (rows + 1) * (columns + 1))
    for i in stride(from: rows - 1, through: 0, by: -1) {
      for j in stride(from: columns - 1, through: 0, by: -1) {
        let here = i * (columns + 1) + j
        if equal(oldMiddle.lowerBound + i, newMiddle.lowerBound + j) {
          lengths[here] = lengths[(i + 1) * (columns + 1) + j + 1] + 1
        } else {
          lengths[here] = max(lengths[(i + 1) * (columns + 1) + j], lengths[i * (columns + 1) + j + 1])
        }
      }
    }
    var i = 0
    var j = 0
    while i < rows, j < columns {
      if equal(oldMiddle.lowerBound + i, newMiddle.lowerBound + j) {
        oldKept[oldMiddle.lowerBound + i] = true
        newKept[newMiddle.lowerBound + j] = true
        i += 1
        j += 1
      } else if lengths[(i + 1) * (columns + 1) + j] >= lengths[i * (columns + 1) + j + 1] {
        i += 1
      } else {
        j += 1
      }
    }
    return (oldKept, newKept)
  }

  /// The changed tokens as ranges, with changed tokens separated only by whitespace merged.
  static func ranges(_ tokens: [Token], kept: [Bool], units: [UInt16]) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var gapIsWhitespace = false
    for index in tokens.indices {
      let token = tokens[index]
      if kept[index] {
        // Unchanged whitespace between two changes still joins them.
        gapIsWhitespace = gapIsWhitespace && token.isWhitespace
        continue
      }
      if let last = ranges.last, gapIsWhitespace || last.upperBound == token.range.lowerBound {
        ranges[ranges.count - 1] = last.lowerBound..<token.range.upperBound
      } else {
        ranges.append(token.range)
      }
      gapIsWhitespace = true
    }
    return ranges
  }
}

import Foundation

/// Where each line of one version of a file side went in another version.
///
/// It is built from one whitespace-insensitive line diff: a patience diff, which anchors on lines unique
/// to both versions, with Myers filling the gaps. A local slide then prefers byte-exact neighbours. It is
/// not git's diff, and it agreed with `git diff --patience -w` on 99.92% of lines in the row-identity spike.
///
/// Live refresh maps rows with it, and comment re-anchoring will map comments with it (milestone 3).
/// Line numbers are 1-based.
public struct LineMap: Sendable {
  public enum Destination: Hashable, Sendable {
    /// The same bytes, at this line.
    case exact(Int)
    /// The same text apart from whitespace, at this line.
    case whitespace(Int)
    /// Removed, and its gap now holds other lines. `guess` is the line in the same position of the gap.
    case replaced(guess: Int, in: ClosedRange<Int>)
    /// Removed with nothing in its place. `after` is the last surviving line before it, or 0.
    case deleted(after: Int)

    /// The line it survives as, if it survives.
    public var line: Int? {
      switch self {
      case let .exact(line), let .whitespace(line): line
      case .replaced, .deleted: nil
      }
    }
  }

  public let previousLineCount: Int
  public let currentLineCount: Int
  public let isIdentity: Bool
  // Indexed by previous line - 1: 0 exact, 1 whitespace, 2 replaced, 3 deleted.
  private var kinds: [UInt8] = []
  private var targets: [Int32] = []
  private var gapStarts: [Int32] = []
  private var gapEnds: [Int32] = []
  // Indexed by current line - 1: the previous line it came from, or 0.
  private var sources: [Int32] = []

  public static func identity(lineCount: Int) -> LineMap {
    LineMap(previous: lineCount, current: lineCount, identity: true)
  }

  private init(previous: Int, current: Int, identity: Bool) {
    previousLineCount = previous
    currentLineCount = current
    isIdentity = identity
  }

  public init(from previous: FileContent, to current: FileContent) {
    if previous.id == current.id {
      self.init(previous: previous.lineCount, current: current.lineCount, identity: true)
      return
    }
    self.init(from: LineHashes(previous), to: LineHashes(current))
  }

  /// Exact means the same bytes, carriage return included: hashes only find candidates, and equal hashes
  /// are confirmed byte by byte, so a hash collision can never keep stale text.
  init(from a: LineHashes, to b: LineHashes) {
    self.init(previous: a.count, current: b.count, identity: false)
    var matches = LineDiff.matches(a.normalized, b.normalized)

    // When a match is whitespace-only and an unmatched neighbour with the same text is byte-identical,
    // the match moves to it. Deleting one of "  }" and "}" then keeps the right brace.
    var matchedA = [Bool](repeating: false, count: a.count)
    for (i, _) in matches { matchedA[i] = true }
    for k in matches.indices {
      let (i, j) = matches[k]
      guard !a.sameBytes(i, as: b, j) else { continue }
      for offset in [-1, 1, -2, 2] {
        let candidate = i + offset
        guard candidate >= 0, candidate < a.count, !matchedA[candidate], a.normalized[candidate] == a.normalized[i],
          a.sameBytes(candidate, as: b, j)
        else { continue }
        if abs(offset) == 2 {
          let middle = i + offset / 2
          guard !matchedA[middle], a.normalized[middle] == a.normalized[i] else { continue }
        }
        matchedA[i] = false
        matchedA[candidate] = true
        matches[k] = (candidate, j)
        break
      }
    }

    kinds = [UInt8](repeating: 3, count: a.count)
    targets = [Int32](repeating: 0, count: a.count)
    gapStarts = [Int32](repeating: 0, count: a.count)
    gapEnds = [Int32](repeating: 0, count: a.count)
    sources = [Int32](repeating: 0, count: b.count)
    var lastA = -1
    var lastB = -1
    func gap(until endA: Int, _ endB: Int) {
      let startA = lastA + 1
      let startB = lastB + 1
      guard startA < endA else { return }
      for i in startA..<endA {
        if startB < endB {
          kinds[i] = 2
          targets[i] = Int32(min(startB + (i - startA), endB - 1) + 1)
          gapStarts[i] = Int32(startB + 1)
          gapEnds[i] = Int32(endB)
        } else {
          kinds[i] = 3
          targets[i] = Int32(lastB + 1)
        }
      }
    }
    for (i, j) in matches {
      gap(until: i, j)
      kinds[i] = a.sameBytes(i, as: b, j) ? 0 : 1
      targets[i] = Int32(j + 1)
      sources[j] = Int32(i + 1)
      lastA = i
      lastB = j
    }
    gap(until: a.count, b.count)
  }

  /// Where a previous line went.
  public func destination(of line: Int) -> Destination {
    if isIdentity { return .exact(line) }
    guard line >= 1, line <= previousLineCount else { return .deleted(after: currentLineCount) }
    let index = line - 1
    switch kinds[index] {
    case 0: return .exact(Int(targets[index]))
    case 1: return .whitespace(Int(targets[index]))
    case 2: return .replaced(guess: Int(targets[index]), in: Int(gapStarts[index])...Int(gapEnds[index]))
    default: return .deleted(after: Int(targets[index]))
    }
  }

  /// The previous line a current line came from, or nil if it is new.
  public func source(of line: Int) -> Int? {
    if isIdentity { return line }
    guard line >= 1, line <= currentLineCount else { return nil }
    let value = sources[line - 1]
    return value == 0 ? nil : Int(value)
  }
}

/// Per-line hashes of one file version: of the exact bytes, carriage return included, and with all
/// whitespace removed.
struct LineHashes {
  var raw: [UInt64]
  var normalized: [UInt64]
  /// The text the hashes came from, to confirm that equal hashes mean equal bytes.
  let content: FileContent?
  var count: Int { raw.count }

  init(_ content: FileContent) {
    self.content = content
    raw = []
    normalized = []
    raw.reserveCapacity(content.lineCount)
    normalized.reserveCapacity(content.lineCount)
    for line in stride(from: 1, through: content.lineCount, by: 1) {
      var exact: UInt64 = 0xcbf2_9ce4_8422_2325
      var loose: UInt64 = 0xcbf2_9ce4_8422_2325
      for byte in content.lineBytes(line, keepingCarriageReturn: true) {
        exact = (exact ^ UInt64(byte)) &* 0x100_0000_01b3
        if byte != 0x20, byte != 0x09, byte != 0x0D, byte != 0x0B, byte != 0x0C {
          loose = (loose ^ UInt64(byte)) &* 0x100_0000_01b3
        }
      }
      raw.append(exact)
      normalized.append(loose)
    }
  }

  init(raw: [UInt64], normalized: [UInt64]) {
    self.raw = raw
    self.normalized = normalized
    self.content = nil
  }

  /// Whether line `i` (0-based) has exactly the bytes of line `j` of `other`.
  func sameBytes(_ i: Int, as other: LineHashes, _ j: Int) -> Bool {
    guard raw[i] == other.raw[j] else { return false }
    guard let content, let otherContent = other.content else { return true }
    return content.lineBytes(i + 1, keepingCarriageReturn: true)
      == otherContent.lineBytes(j + 1, keepingCarriageReturn: true)
  }
}

/// Line diff on hashes: patience anchors on lines unique to both ranges, Myers inside the gaps.
enum LineDiff {
  /// A gap whose edit distance exceeds this is treated as a full replacement. The trace takes about
  /// D² integers, so 1,000 bounds it near 8 MB.
  static let maximumEditDistance = 1_000

  /// Matched index pairs, 0-based, in increasing order.
  ///
  /// Iterative, with an explicit stack, so adversarial input cannot recurse deeply.
  static func matches(_ a: [UInt64], _ b: [UInt64]) -> [(Int, Int)] {
    enum Work {
      case range(Int, Int, Int, Int)
      case match(Int, Int)
    }
    var output: [(Int, Int)] = []
    output.reserveCapacity(min(a.count, b.count))
    var stack: [Work] = [.range(0, a.count, 0, b.count)]
    while let work = stack.popLast() {
      guard case var .range(startA, endA, startB, endB) = work else {
        if case let .match(i, j) = work { output.append((i, j)) }
        continue
      }
      while startA < endA, startB < endB, a[startA] == b[startB] {
        output.append((startA, startB))
        startA += 1
        startB += 1
      }
      var suffix = 0
      while endA > startA, endB > startB, a[endA - 1] == b[endB - 1] {
        endA -= 1
        endB -= 1
        suffix += 1
      }
      // Pushed in reverse, so they come off the stack in order.
      for offset in stride(from: suffix - 1, through: 0, by: -1) { stack.append(.match(endA + offset, endB + offset)) }
      guard startA < endA, startB < endB else { continue }
      let anchors = uniqueAnchors(a, b, startA, endA, startB, endB)
      if anchors.isEmpty {
        var gap: [(Int, Int)] = []
        myers(a, b, startA, endA, startB, endB, &gap)
        for pair in gap.reversed() { stack.append(.match(pair.0, pair.1)) }
        continue
      }
      var pieces: [Work] = []
      var lastA = startA
      var lastB = startB
      for (i, j) in anchors {
        pieces.append(.range(lastA, i, lastB, j))
        pieces.append(.match(i, j))
        lastA = i + 1
        lastB = j + 1
      }
      pieces.append(.range(lastA, endA, lastB, endB))
      stack += pieces.reversed()
    }
    return output
  }

  /// Lines that occur once in each range, reduced to the longest increasing run by position in `b`.
  private static func uniqueAnchors(
    _ a: [UInt64], _ b: [UInt64], _ startA: Int, _ endA: Int, _ startB: Int, _ endB: Int
  ) -> [(Int, Int)] {
    struct Seen {
      var countA: UInt8
      var countB: UInt8
      var indexB: Int32
    }
    var seen: [UInt64: Seen] = [:]
    seen.reserveCapacity((endA - startA) + (endB - startB))
    for i in startA..<endA {
      if var entry = seen[a[i]] {
        if entry.countA < 2 { entry.countA += 1 }
        seen[a[i]] = entry
      } else {
        seen[a[i]] = Seen(countA: 1, countB: 0, indexB: -1)
      }
    }
    for j in startB..<endB {
      guard var entry = seen[b[j]] else { continue }
      if entry.countB < 2 {
        entry.countB += 1
        entry.indexB = Int32(j)
      }
      seen[b[j]] = entry
    }
    var pairs: [(Int, Int)] = []
    for i in startA..<endA {
      if let entry = seen[a[i]], entry.countA == 1, entry.countB == 1 { pairs.append((i, Int(entry.indexB))) }
    }
    guard !pairs.isEmpty else { return [] }
    var tails: [Int] = []
    var previous = [Int](repeating: -1, count: pairs.count)
    for (k, pair) in pairs.enumerated() {
      var low = 0
      var high = tails.count
      while low < high {
        let middle = (low + high) / 2
        if pairs[tails[middle]].1 < pair.1 { low = middle + 1 } else { high = middle }
      }
      if low > 0 { previous[k] = tails[low - 1] }
      if low == tails.count { tails.append(k) } else { tails[low] = k }
    }
    var result: [(Int, Int)] = []
    var k = tails.last ?? -1
    while k >= 0 {
      result.append(pairs[k])
      k = previous[k]
    }
    return result.reversed()
  }

  /// O((N+M)D) Myers with a stored trace. A gap past the edit-distance limit gets no matches.
  private static func myers(
    _ a: [UInt64], _ b: [UInt64], _ startA: Int, _ endA: Int, _ startB: Int, _ endB: Int,
    _ output: inout [(Int, Int)]
  ) {
    let n = endA - startA
    let m = endB - startB
    let maximum = min(n + m, maximumEditDistance)
    let offset = maximum + 1
    var v = [Int](repeating: 0, count: 2 * maximum + 3)
    var trace: [Int] = []
    var traceStarts: [Int] = []
    var finalD: Int?
    search: for d in 0...maximum {
      traceStarts.append(trace.count)
      trace.append(contentsOf: v[(offset - d - 1)...(offset + d + 1)])
      var k = -d
      while k <= d {
        var x =
          (k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1])) ? v[offset + k + 1] : v[offset + k - 1] + 1
        var y = x - k
        while x < n, y < m, a[startA + x] == b[startB + y] {
          x += 1
          y += 1
        }
        v[offset + k] = x
        if x >= n, y >= m {
          finalD = d
          break search
        }
        k += 2
      }
    }
    guard let finalD else { return }
    var x = n
    var y = m
    var matches: [(Int, Int)] = []
    var d = finalD
    while d >= 0 {
      let base = traceStarts[d]
      func previousV(_ k: Int) -> Int { trace[base + k + d + 1] }
      let k = x - y
      if d == 0 {
        while x > 0, y > 0 {
          x -= 1
          y -= 1
          matches.append((startA + x, startB + y))
        }
        break
      }
      let previousK = (k == -d || (k != d && previousV(k - 1) < previousV(k + 1))) ? k + 1 : k - 1
      let previousX = previousV(previousK)
      let previousY = previousX - previousK
      let snakeX = previousK == k + 1 ? previousX : previousX + 1
      let snakeY = snakeX - k
      while x > snakeX, y > snakeY {
        x -= 1
        y -= 1
        matches.append((startA + x, startB + y))
      }
      x = previousX
      y = previousY
      d -= 1
    }
    output.append(contentsOf: matches.reversed())
  }
}

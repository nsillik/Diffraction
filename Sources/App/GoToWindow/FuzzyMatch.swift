/// Where a query's characters are in a text, in order but not always together, as in Xcode's Open Quickly.
///
/// Of all the ways to match, it is the one that scores best: characters that start a path component or a word,
/// or follow the one before, score more, and gaps cost. So `sw9373` finds `nsillik-sw-9373-list` by its `sw`
/// and `9373`, not by the first `s`.
nonisolated struct FuzzyMatch: Equatable, Sendable {
  var score: Int
  /// The matched characters' offsets in the text, ascending.
  var offsets: [Int]

  private static let componentStart = 10
  private static let wordStart = 8
  private static let consecutive = 9
  private static let gapStart = 3
  private static let gapExtension = 1
  private static let wholeText = 10

  /// Nil when the text does not have the query's characters in order, or the query is empty. Case is ignored.
  init?(_ query: String, in text: String) {
    let characters = Array(text)
    let wanted = query.map { $0.lowercased() }
    let found = characters.map { $0.lowercased() }
    guard !wanted.isEmpty, wanted.count <= found.count else { return nil }

    // scores[i][j] is the best score with the query's character i matched at the text's character j, and
    // previous[i][j] is where its character i - 1 is then.
    let noScores = [Int?](repeating: nil, count: found.count)
    var scores = [[Int?]](repeating: noScores, count: wanted.count)
    var previous = [[Int]](repeating: [Int](repeating: -1, count: found.count), count: wanted.count)
    for i in wanted.indices {
      // The best match of the character before, with a gap since.
      var gapped: (score: Int, offset: Int)?
      for j in i..<found.count {
        if i > 0, j > 1 {
          gapped?.score -= Self.gapExtension
          if let score = scores[i - 1][j - 2], score - Self.gapStart > gapped?.score ?? .min {
            gapped = (score - Self.gapStart, j - 2)
          }
        }
        guard wanted[i] == found[j] else { continue }
        let start = Self.startBonus(at: j, in: characters)
        guard i > 0 else {
          scores[i][j] = start
          continue
        }
        if let gapped {
          scores[i][j] = gapped.score + start
          previous[i][j] = gapped.offset
        }
        if let score = scores[i - 1][j - 1] {
          let adjacent = score + max(start, Self.consecutive)
          if adjacent >= scores[i][j] ?? .min {
            scores[i][j] = adjacent
            previous[i][j] = j - 1
          }
        }
      }
    }

    var best: (score: Int, offset: Int)?
    for (offset, score) in scores[wanted.count - 1].enumerated() {
      if let score, score > best?.score ?? .min { best = (score, offset) }
    }
    guard let best else { return nil }
    var offsets = [best.offset]
    for i in wanted.indices.dropFirst().reversed() { offsets.append(previous[i][offsets[offsets.count - 1]]) }
    self.offsets = offsets.reversed()
    score = best.score + (wanted.count == found.count ? Self.wholeText : 0)
  }

  private static func startBonus(at offset: Int, in text: [Character]) -> Int {
    guard offset > 0, text[offset - 1] != "/" else { return componentStart }
    let before = text[offset - 1]
    let character = text[offset]
    guard character.isLetter || character.isNumber else { return 0 }
    let startsWord =
      !(before.isLetter || before.isNumber)
      || (before.isLowercase && character.isUppercase)
      || before.isNumber != character.isNumber
    return startsWord ? wordStart : 0
  }
}

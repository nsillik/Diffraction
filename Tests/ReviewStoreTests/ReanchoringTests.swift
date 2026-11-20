import Foundation
import Git
import Testing

@testable import ReviewStore

/// The re-anchoring rules of docs/agentic-features.md, "Re-anchoring". Rules 4 and 5 follow the row-identity
/// spike's synthetic edit types: editAll, replaceUnrelated, moveToOtherFile, deleteWithDuplicate, and short
/// cross-file moves.
@Suite struct ReanchoringTests {
  static let original = content(
    """
    import Foundation

    struct Cart {
      var items: [Item] = []

      func subtotal() -> Decimal {
        items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }
      }

      func tax(rate: Decimal) -> Decimal {
        subtotal() * rate
      }
    }

    """)

  func anchor(_ lines: ClosedRange<Int>, to text: String?) -> LineAnchor {
    Reanchoring.anchor(lines: lines, in: Self.original, to: text.map(content))
  }

  /// Rule 5 rules a file out by its lines' hashes before reading it in full (issue #62). Whitespace does not
  /// count, as in the full comparison, and a file missing any line of the block is out.
  @Test func lineHashesRuleOutFilesWithoutEveryLineOfTheBlock() {
    let block = content("let subtotalAmount = 1\nlet discountedPrice = 2\n")
    let hashes = Reanchoring.squeezedHashes(of: block, lines: 1...2)
    let reindented = Reanchoring.LineHashes(content("// prices\n    let subtotalAmount = 1\n\tlet discountedPrice = 2\n"))
    let partial = Reanchoring.LineHashes(content("let subtotalAmount = 1\nlet shipping = 3\n"))
    #expect(reindented.mightContain(hashes))
    #expect(!partial.mightContain(hashes))
    #expect(Reanchoring.squeezedHashes(of: block, lines: 2...3).isEmpty)
  }

  @Test func theSameContentKeepsTheSameLines() {
    #expect(Reanchoring.anchor(lines: 6...8, in: Self.original, to: Self.original) == LineAnchor(status: .current, lines: 6...8))
  }

  @Test func linesShiftedByEditsElsewhereAreCurrent() {
    let edited = Self.original.text.replacingOccurrences(of: "import Foundation\n", with: "import Foundation\nimport OSLog\n\n")
    #expect(anchor(6...8, to: edited) == LineAnchor(status: .current, lines: 8...10))
  }

  @Test func whitespaceChangesStayCurrent() {
    let reindented = Self.original.text.replacingOccurrences(
      of: "    items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }",
      with: "        items.reduce(0) {  $0 + $1.price * Decimal($1.quantity) }")
    #expect(anchor(6...8, to: reindented) == LineAnchor(status: .current, lines: 6...8))
  }

  @Test func linesInsertedAmongTheCommentedOnesAreChanged() {
    let inserted = Self.original.text.replacingOccurrences(
      of: "  func subtotal() -> Decimal {\n", with: "  func subtotal() -> Decimal {\n    // Sums prices.\n")
    #expect(anchor(6...8, to: inserted) == LineAnchor(status: .changed, lines: 6...9))
  }

  @Test func anEditedLineInTheRangeIsChanged() {
    let edited = Self.original.text.replacingOccurrences(
      of: "items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }", with: "items.map(\\.total).reduce(0, +)")
    #expect(anchor(6...8, to: edited) == LineAnchor(status: .changed, lines: 6...8))
  }

  @Test func anExactBlockMovedInTheFileIsMoved() {
    // tax() moves above subtotal(); the diff sees it deleted and added again.
    let moved = """
      import Foundation

      struct Cart {
        var items: [Item] = []

        func tax(rate: Decimal) -> Decimal {
          subtotal() * rate
        }

        func subtotal() -> Decimal {
          items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }
        }
      }

      """
    #expect(anchor(10...12, to: moved) == LineAnchor(status: .moved, lines: 6...8))
  }

  @Test func onlyTrivialSurvivorsOutdateTheComment() {
    // Both functions are rewritten; only `}` lines survive, and they repeat, so they do not count.
    let rewritten = """
      import Foundation

      struct Cart {
        var items: [Item] = []

        var total: Decimal {
          fatalError()
        }
      }

      """
    let result = anchor(10...12, to: rewritten)
    #expect(result.status == .outdated)
    #expect(result.lines == nil)
    #expect(result.deletionSite != nil)
  }

  @Test func aDeletedFileOutdatesTheComment() {
    #expect(anchor(2...3, to: nil) == .outdated(after: 0))
  }

  @Test func outOfRangeLinesAreOutdated() {
    #expect(anchor(30...31, to: Self.original.text) == .outdated(after: 0))
  }

  @Test func aCommentReturnsWhenItsCodeReturns() {
    let deleted = Self.original.text.replacingOccurrences(
      of: "  func tax(rate: Decimal) -> Decimal {\n    subtotal() * rate\n  }\n", with: "")
    #expect(anchor(10...12, to: deleted).status == .outdated)
    // Re-anchoring starts from the stored version, so restoring the code restores the comment.
    #expect(anchor(10...12, to: Self.original.text) == LineAnchor(status: .current, lines: 10...12))
  }

  /// One context places many comments with one line map, and agrees with placing each alone.
  @Test func aSharedContextAgreesWithPlacingEachComment() {
    let edited = content(
      "// header\n" + Self.original.text.replacingOccurrences(of: "    subtotal() * rate\n", with: ""))
    let context = Reanchoring.Context(original: Self.original, current: edited)
    for start in 1...Self.original.lineCount {
      for end in start...min(Self.original.lineCount, start + 2) {
        #expect(context.anchor(lines: start...end) == Reanchoring.anchor(lines: start...end, in: Self.original, to: edited))
      }
    }
  }

  // MARK: Rule 4

  /// editAll: every significant line of the range was edited, so nothing survives, but the replacement is
  /// similar. The comment follows it, as changed.
  @Test func linesReplacedBySimilarOnesAreChanged() {
    let edited = Self.original.text
      .replacingOccurrences(of: "  func tax(rate: Decimal) -> Decimal {", with: "  func taxAmount(rate: Decimal) -> Decimal {")
      .replacingOccurrences(of: "    subtotal() * rate\n", with: "    subtotalAmount() * rate\n")
    #expect(anchor(10...11, to: edited) == LineAnchor(status: .changed, lines: 10...11))
  }

  /// A single line rewritten, such as a renamed call, follows its replacement.
  @Test func aSingleEditedLineFollowsItsReplacement() {
    let edited = Self.original.text.replacingOccurrences(of: "    subtotal() * rate\n", with: "    subtotal() * taxRate\n")
    #expect(anchor(11...11, to: edited) == LineAnchor(status: .changed, lines: 11...11))
  }

  /// replaceUnrelated: lines replaced by unrelated code are outdated, not attached to it.
  @Test func linesReplacedByUnrelatedOnesAreOutdated() {
    let replaced = Self.original.text.replacingOccurrences(
      of: "  func tax(rate: Decimal) -> Decimal {\n    subtotal() * rate\n",
      with: "  var isEmpty: Bool {\n    items.count == 0\n")
    #expect(anchor(10...11, to: replaced).status == .outdated)
  }

  /// A replacement far longer than the range is not a like-for-like rewrite.
  @Test func aMuchLongerReplacementIsNotFollowed() {
    let filler = (1...20).map { "    let line\($0) = subtotal() * rate\($0)\n" }.joined()
    let replaced = Self.original.text.replacingOccurrences(of: "    subtotal() * rate\n", with: filler)
    #expect(anchor(11...11, to: replaced).status == .outdated)
  }

  @Test func diceMeasuresSharedBigrams() {
    #expect(Reanchoring.dice(Array("abcd".utf8), Array("abcd".utf8)) == 1)
    #expect(Reanchoring.dice(Array("abcd".utf8), Array("wxyz".utf8)) == 0)
    #expect(Reanchoring.dice(Array("night".utf8), Array("nacht".utf8)) == 0.25)
    #expect(Reanchoring.dice([], []) == 1)
    #expect(Reanchoring.squeezed(Array(" a\tb \r".utf8)[...]) == Array("ab".utf8))
  }

  // MARK: Rule 5

  /// subtotal() and its body, 54 identifier characters, as the block that moves. tax() alone has 37, under
  /// rule 5's 40.
  static let movedBlock =
    "  func subtotal() -> Decimal {\n    items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }\n  }\n"
  static let withoutTax = original.text.replacingOccurrences(of: "\n" + movedBlock, with: "")

  func elsewhere(_ files: [(String, String, String?)]) -> [Reanchoring.OtherFile] {
    files.map { Reanchoring.OtherFile(path: $0.0, current: content($0.1), base: $0.2.map(content)) }
  }

  func anchor(_ lines: ClosedRange<Int>, to text: String?, elsewhere files: [(String, String, String?)]) -> LineAnchor {
    Reanchoring.Context(original: Self.original, current: text.map(content))
      .anchor(lines: lines, elsewhere: elsewhere(files), path: "Cart.swift")
  }

  /// moveToOtherFile: the exact block now sits in another changed file, and was not there before.
  @Test func aBlockMovedToAnotherFileFollowsIt() {
    let tax = "import Foundation\n\nextension Cart {\n" + Self.movedBlock + "}\n"
    let result = anchor(6...8, to: Self.withoutTax, elsewhere: [("Tax.swift", tax, nil), ("Other.swift", "let x = 1\n", "")])
    #expect(result == LineAnchor(status: .moved, lines: 4...6, path: "Tax.swift"))
  }

  /// A move that also changes indentation is still the same block, ignoring whitespace.
  @Test func aMovedBlockMayBeReindented() {
    let tax = "enum Tax {\n  " + Self.movedBlock.replacingOccurrences(of: "\n  ", with: "\n    ") + "}\n"
    let result = anchor(6...8, to: Self.withoutTax, elsewhere: [("Tax.swift", tax, "enum Tax {\n}\n")])
    #expect(result.status == .moved)
    #expect(result.path == "Tax.swift")
    #expect(result.lines == 2...4)
  }

  /// A file that is gone can still have moved whole.
  @Test func aGoneFilesBlockFollowsItsMove() {
    let tax = Self.movedBlock
    #expect(anchor(6...8, to: nil, elsewhere: [("Tax.swift", tax, nil)]) == LineAnchor(status: .moved, lines: 1...3, path: "Tax.swift"))
  }

  /// deleteWithDuplicate: a copy that was already in the other file's base is no evidence of a move.
  @Test func aBlockAlreadyInTheOtherFilesBaseIsNotFollowed() {
    let tax = "// old copy\n" + Self.movedBlock
    let result = anchor(6...8, to: Self.withoutTax, elsewhere: [("Tax.swift", tax + "// more\n", tax)])
    #expect(result.status == .outdated)
    #expect(result.path == nil)
  }

  /// Two other files with the block, or two copies in one, are ambiguous.
  @Test func anAmbiguousMoveIsNotFollowed() {
    let two = anchor(6...8, to: Self.withoutTax, elsewhere: [("A.swift", Self.movedBlock, nil), ("B.swift", Self.movedBlock, nil)])
    #expect(two.status == .outdated)
    let twice = anchor(6...8, to: Self.withoutTax, elsewhere: [("A.swift", Self.movedBlock + Self.movedBlock, nil)])
    #expect(twice.status == .outdated)
  }

  /// A short block, under 40 identifier characters, is not followed to another file, as `git blame -C`.
  @Test func aShortBlockIsNotFollowedToAnotherFile() {
    let context = Reanchoring.Context(original: Self.original, current: content(Self.withoutTax))
    #expect(!context.mightHaveMovedElsewhere(lines: 7...7))
    #expect(!context.mightHaveMovedElsewhere(lines: 10...12))
    #expect(context.mightHaveMovedElsewhere(lines: 6...8))
    let line = "    items.reduce(0) { $0 + $1.price * Decimal($1.quantity) }\n"
    let result = anchor(7...7, to: Self.withoutTax, elsewhere: [("Tax.swift", line, nil)])
    #expect(result.status == .outdated)
  }

  /// The comment's own file is never searched as "another" file.
  @Test func theCommentsOwnFileIsNotAnotherFile() {
    let result = anchor(6...8, to: Self.withoutTax, elsewhere: [("Cart.swift", Self.original.text, nil)])
    #expect(result.status == .outdated)
  }

  /// A comment follows its file through a rename: on the new side by git's pairing, and on the old side by
  /// the base path. A copy's source is not a rename.
  @Test func aCommentsFileIsFoundThroughARename() {
    let blob = ObjectID(String(repeating: "a", count: 40))
    var builder = DiffDocumentBuilder(
      comparison: ResolvedComparison(comparison: .workingTree, base: .commit(blob), head: .workingTree))
    builder.appendTextFile(
      status: .renamed(from: "Old.swift", similarity: 90), old: FileSide(path: "Old.swift", mode: .regular, blob: blob),
      new: FileSide(path: "New.swift", mode: .regular, blob: blob), hunks: [])
    builder.appendTextFile(
      status: .copied(from: "Source.swift", similarity: 90), old: FileSide(path: "Source.swift", mode: .regular, blob: blob),
      new: FileSide(path: "Copy.swift", mode: .regular, blob: blob), hunks: [])
    let document = builder.build()
    #expect(document.fileIndex(following: "New.swift", side: .new) == 0)
    #expect(document.fileIndex(following: "Old.swift", side: .new) == 0)
    #expect(document.fileIndex(following: "Old.swift", side: .old) == 0)
    #expect(document.fileIndex(following: "Source.swift", side: .new) == nil)
    #expect(document.fileIndex(following: "Missing.swift", side: .new) == nil)
  }

  @Test func guardsCountIdentifierCharactersAndUniqueness() {
    let text = content("}\n}\nlet value = 1\n")
    #expect(!Reanchoring.isSignificant(1, in: text))
    #expect(Reanchoring.isSignificant(3, in: text))
    #expect(!Reanchoring.isUnique(1, in: text))
    #expect(Reanchoring.isUnique(3, in: text))
    #expect(Reanchoring.identifierCharacters([Array("a_b9 + -".utf8)[...]]) == 4)
  }
}

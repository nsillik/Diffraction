import Foundation
import Git
import Testing

@testable import ReviewStore

/// The milestone 2 re-anchoring rules: 0, 1, 2, 3, and 6 of docs/agentic-features.md, "Re-anchoring".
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

  @Test func guardsCountIdentifierCharactersAndUniqueness() {
    let text = content("}\n}\nlet value = 1\n")
    #expect(!Reanchoring.isSignificant(1, in: text))
    #expect(Reanchoring.isSignificant(3, in: text))
    #expect(!Reanchoring.isUnique(1, in: text))
    #expect(Reanchoring.isUnique(3, in: text))
    #expect(Reanchoring.identifierCharacters([Array("a_b9 + -".utf8)[...]]) == 4)
  }
}

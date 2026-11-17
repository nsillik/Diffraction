import Testing

@testable import DiffViewer

@Suite struct WordDiffTests {
  func changes(_ old: String, _ new: String, ignoringWhitespace: Bool = false) -> (old: [String], new: [String])? {
    guard let found = WordDiff.changes(old: old, new: new, ignoringWhitespace: ignoringWhitespace) else { return nil }
    func text(_ line: String, _ ranges: [Range<Int>]) -> [String] {
      let units = Array(line.utf16)
      return ranges.map { String(decoding: units[$0], as: UTF16.self) }
    }
    return (text(old, found.old), text(new, found.new))
  }

  @Test func marksTheChangedTokens() throws {
    let found = try #require(changes("  return total * 7 + 1", "  return total * 70 + discount"))
    #expect(found.old == ["7", "1"])
    #expect(found.new == ["70", "discount"])
  }

  @Test func anInsertionMarksOnlyTheNewSide() throws {
    let found = try #require(changes("func value(_ items: [Int]) -> Int {", "func value(_ items: [Int], tax: Double) -> Int {"))
    #expect(found.old == [])
    #expect(found.new == [", tax: Double"])
  }

  @Test func changesSeparatedOnlyByWhitespaceMerge() throws {
    let found = try #require(changes("let a = first + second + third", "let a = one two + third"))
    #expect(found.old == ["first + second"])
    #expect(found.new == ["one two"])
  }

  @Test func indentationIsAChangeUnlessWhitespaceIsIgnored() throws {
    let found = try #require(changes("  let total = 0", "    let total = 0"))
    #expect(found.old == ["  "])
    #expect(found.new == ["    "])
    #expect(changes("  let total = 0", "    let total = 0", ignoringWhitespace: true) == nil)
    let mixed = try #require(changes("  let total = 0", "    let sum = 0", ignoringWhitespace: true))
    #expect(mixed.old == ["total"])
    #expect(mixed.new == ["sum"])
  }

  @Test func linesWithLittleInCommonGetNoMarks() {
    #expect(changes("return value", "throw Failure.missing(path)") == nil)
    #expect(changes("old 6", "new 6") == nil)
  }

  @Test func identicalAndVeryLongLinesGetNoMarks() {
    #expect(changes("same", "same") == nil)
    let long = String(repeating: "a ", count: WordDiff.maximumLineLength)
    #expect(changes(long, long + "b") == nil)
  }

  @Test func rangesAreUTF16Offsets() throws {
    let found = try #require(changes("let name = \"Zoë 🎉\"", "let name = \"Zoë 🎈\""))
    #expect(found.old == ["🎉"])
    #expect(found.new == ["🎈"])
    let letters = try #require(changes("let größe = 1", "let größe = 2"))
    #expect(letters.old == ["1"])
  }

  @Test func tokensSplitWordsSpacesAndPunctuation() {
    let units = Array("a_b1  (x)".utf16)
    let tokens = WordDiff.tokens(units).map { String(decoding: units[$0.range], as: UTF16.self) }
    #expect(tokens == ["a_b1", "  ", "(", "x", ")"])
  }
}

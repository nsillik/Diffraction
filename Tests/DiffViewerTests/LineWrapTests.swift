import Testing

@testable import DiffViewer

/// Where lines break when wrapped (issue #44).
@Suite struct LineWrapTests {
  func wrap(_ text: String, columns: Int) -> WrappedLine {
    LineWrapper.wrap(ArraySlice(Array(text.utf8)), columns: columns)
  }

  /// The visual lines of a wrapped line, as text.
  func lines(_ text: String, columns: Int) -> [String] {
    let wrapped = wrap(text, columns: columns)
    let utf16 = Array(text.utf16)
    return (0..<wrapped.lineCount).map { index in
      String(decoding: utf16[wrapped.range(ofVisualLine: index, length: utf16.count)], as: UTF16.self)
    }
  }

  @Test func aLineThatFitsDoesNotWrap() {
    #expect(wrap("let total = 1", columns: 20) == .single)
    #expect(wrap("", columns: 20) == .single)
    #expect(wrap(String(repeating: "x", count: 20), columns: 20) == .single)
  }

  @Test func linesBreakAfterWhitespace() {
    #expect(lines("let total = values.reduce(0, +)", columns: 16) == ["let total = ", "values.reduce(0, ", "+)"])
  }

  @Test func aWordTooLongForALineBreaksWhereTheLineEnds() {
    #expect(lines("abcdefghijklmnopqrstuvwxyz", columns: 10) == ["abcdefghij", "klmnopqrst", "uvwxyz"])
  }

  @Test func continuationLinesLineUpAfterTheIndent() {
    let wrapped = wrap("        return first + second + third", columns: 20)
    #expect(wrapped.indent == 8)
    #expect(lines("        return first + second + third", columns: 20) == ["        return first ", "+ second + ", "third"])
    // An indent wider than half the line is held to half, so continuations keep some room.
    #expect(wrap(String(repeating: " ", count: 30) + "word word word word", columns: 20).indent == 10)
    // A line that does not wrap has no indent.
    #expect(wrap("    short", columns: 20).indent == 0)
  }

  @Test func aTabRunsToTheNextStopOfFour() {
    // A tab then "x" takes five columns, so eight tabs and words wrap where columns say, not bytes.
    let wrapped = wrap("\tab\tcd\tef\tgh\tij", columns: 10)
    #expect(wrapped.indent == 4)
    #expect(lines("\tab\tcd\tef\tgh\tij", columns: 10) == ["\tab\tcd\t", "ef\tgh\t", "ij"])
  }

  @Test func wideCharactersTakeTwoColumnsAndClustersStayWhole() {
    // Six CJK characters are twelve columns.
    #expect(lines("漢字漢字漢字", columns: 8) == ["漢字漢字", "漢字"])
    // A family emoji is one cluster of eleven UTF-16 units and is never split.
    let family = "👨‍👩‍👧‍👦"
    let text = "ab " + family + family + family + " cd"
    let wrapped = lines(text, columns: 8)
    #expect(wrapped.joined() == text)
    #expect(wrapped.allSatisfy { !$0.unicodeScalars.contains { $0.value == 0x200D } || $0.contains(family) })
  }

  @Test func aVeryNarrowWidthStillWrapsToTheMinimum() {
    #expect(wrap("abcdefghijkl", columns: 2).breaks == [8])
  }

  @Test func visualLinesFindTheirOffsets() {
    let wrapped = WrappedLine(breaks: [5, 12], indent: 2)
    #expect(wrapped.range(ofVisualLine: 0, length: 20) == 0..<5)
    #expect(wrapped.range(ofVisualLine: 1, length: 20) == 5..<12)
    #expect(wrapped.range(ofVisualLine: 2, length: 20) == 12..<20)
    #expect(wrapped.visualLine(containing: 0) == 0)
    #expect(wrapped.visualLine(containing: 4) == 0)
    #expect(wrapped.visualLine(containing: 5) == 1)
    #expect(wrapped.visualLine(containing: 19) == 2)
  }

  @Test func aMillionCharactersWrapQuickly() {
    let line = ArraySlice(Array(repeating: UInt8(ascii: "a"), count: 1_000_000))
    let wrapped = LineWrapper.wrap(line, columns: 100)
    #expect(wrapped.lineCount == 10_000)
  }
}

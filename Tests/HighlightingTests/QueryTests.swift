import CTreeSitter
import Foundation
import Testing

@testable import Highlighting

/// Predicate evaluation, checked with small queries against the JavaScript grammar.
@Suite struct QueryTests {
  let grammar = Grammar(.javascript)!

  /// The text of every node captured as `@hit` by matches that pass their predicates.
  func hits(_ querySource: String, in text: String) throws -> [String] {
    let query = try CompiledQuery(source: querySource, grammar: grammar, kind: "test")
    let bytes = Array(text.utf8)
    return try bytes.withUnsafeBufferPointer { source in
      let budget = Budget(cpuLimit: nil)
      let tree = try #require(try Parser().parse(source, grammar: grammar, budget: budget))
      // The cursor keeps the tree alive while matches are read.
      let cursor = QueryCursor()
      cursor.run(query, on: tree, range: nil, budget: budget)
      let hit = query.captureIndex(named: "hit")
      var found: [String] = []
      while let match = cursor.nextMatch() {
        guard query.passes(match, source: source) else { continue }
        for index in 0..<Int(match.capture_count) where match.captures[index].index == hit {
          let node = match.captures[index].node
          found.append(String(decoding: source[Int(ts_node_start_byte(node))..<Int(ts_node_end_byte(node))], as: UTF8.self))
        }
      }
      return found
    }
  }

  let code = "foo(bar); Baz(foo); qux(qux);\n"

  @Test func eqComparesWithAString() throws {
    #expect(try hits(#"((identifier) @hit (#eq? @hit "foo"))"#, in: code) == ["foo", "foo"])
    #expect(try hits(#"((identifier) @hit (#not-eq? @hit "foo"))"#, in: code) == ["bar", "Baz", "qux", "qux"])
  }

  @Test func eqComparesTwoCaptures() throws {
    let query = #"(call_expression function: (identifier) @hit arguments: (arguments (identifier) @arg) (#eq? @hit @arg))"#
    #expect(try hits(query, in: code) == ["qux"])
  }

  @Test func matchUsesARegularExpression() throws {
    #expect(try hits(#"((identifier) @hit (#match? @hit "^[A-Z]"))"#, in: code) == ["Baz"])
    #expect(try hits(#"((identifier) @hit (#not-match? @hit "^[a-z]"))"#, in: code) == ["Baz"])
  }

  @Test func anyOfChecksAList() throws {
    #expect(try hits(#"((identifier) @hit (#any-of? @hit "bar" "Baz"))"#, in: code) == ["bar", "Baz"])
    #expect(try hits(#"((identifier) @hit (#not-any-of? @hit "foo" "qux"))"#, in: code) == ["bar", "Baz"])
  }

  @Test func setStoresPatternProperties() throws {
    let query = try CompiledQuery(
      source: #"((comment) @hit (#set! injection.language "jsdoc") (#set! injection.combined))"#, grammar: grammar,
      kind: "test")
    #expect(query.properties == [["injection.language": "jsdoc", "injection.combined": ""]])
  }

  @Test func aRegexThatDoesNotCompileDisablesItsPattern() throws {
    let source = #"((identifier) @hit (#match? @hit "([unclosed")) ((identifier) @hit (#eq? @hit "bar"))"#
    #expect(try hits(source, in: code) == ["bar"])
    #expect(try CompiledQuery(source: source, grammar: grammar, kind: "test").disabledPatterns == ["([unclosed"])
  }

  @Test func unknownPredicatesPassAndAreListed() throws {
    let source = #"((identifier) @hit (#is-not? local) (#eq? @hit "bar"))"#
    #expect(try hits(source, in: code) == ["bar"])
    #expect(try CompiledQuery(source: source, grammar: grammar, kind: "test").ignoredPredicates == ["is-not?"])
  }

  @Test func aQueryThatDoesNotCompileSaysWhere() {
    #expect(throws: QueryError.self) { try CompiledQuery(source: "(no_such_node) @hit", grammar: grammar, kind: "test") }
  }
}

@Suite struct InjectionTests {
  @Test func markdownFencedCodeIsInjected() throws {
    let text = "# Title\n\n```swift\nlet x = 1\n```\n\n```ts\nconst y: number = 2\n```\n"
    let lines = try styledLines(text, .markdown)
    #expect(lines[0].contains { $0.style == .heading })
    #expect(lines[3].contains(StyledText("let", .keyword)))
    #expect(lines[7].contains(StyledText("const", .keyword)))
  }

  /// The block grammar gives `inline` nodes anonymous children such as `*` and `` ` ``. Excluding every child
  /// from the injected range, as tree-sitter-highlight does, would hide emphasis and code spans.
  @Test func markdownInlineInjectionExcludesOnlyNamedChildren() throws {
    let lines = try styledLines("Some *em*, **strong**, and `code` text.\n", .markdown)
    #expect(lines[0].contains { $0.text.contains("em") && $0.style == .emphasis })
    #expect(lines[0].contains { $0.text.contains("strong") && $0.style == .strong })
    #expect(lines[0].contains { $0.text.contains("code") && $0.style == .raw })
  }

  @Test func injectedRangesSkipNamedChildrenOnly() throws {
    // `foo(a, b)`: the arguments node has named children `a` and `b`, and anonymous `(`, `,` and `)`.
    let grammar = try #require(Grammar(.javascript))
    let bytes = Array("foo(a, b)".utf8)
    let ranges = try bytes.withUnsafeBufferPointer { source in
      let tree = try #require(try Parser().parse(source, grammar: grammar, budget: Budget(cpuLimit: nil)))
      // Nodes point into the tree, so it must outlive every use of them.
      return withExtendedLifetime(tree) {
        let call = ts_node_named_child(ts_node_named_child(tree.rootNode, 0), 0)
        let arguments = ts_node_child_by_field_name(call, "arguments", 9)
        return (
          Highlighter.ranges(of: arguments, includeChildren: false).map { $0.start_byte..<$0.end_byte },
          Highlighter.ranges(of: arguments, includeChildren: true).map { $0.start_byte..<$0.end_byte }
        )
      }
    }
    #expect(ranges.0 == [3..<4, 5..<7, 8..<9])
    #expect(ranges.1 == [3..<9])
  }

  /// Tree-sitter rejects ranges that overlap or run backwards. Parsing the whole file in the injected
  /// language instead would colour it wrongly, so the injection is skipped.
  @Test func rejectedRangesSkipTheInjection() throws {
    let grammar = try #require(Grammar(.javascript))
    let bytes = Array("a b c d".utf8)
    let point = TSPoint(row: 0, column: 0)
    let overlapping = [
      TSRange(start_point: point, end_point: point, start_byte: 2, end_byte: 6),
      TSRange(start_point: point, end_point: point, start_byte: 0, end_byte: 4),
    ]
    let tree = try bytes.withUnsafeBufferPointer { source in
      try Parser().parse(source, grammar: grammar, ranges: overlapping, budget: Budget(cpuLimit: nil))
    }
    #expect(tree == nil)
  }

  @Test func htmlScriptAndStyleAreInjected() throws {
    let lines = try styledLines("<style>p { color: red; }</style>\n<script>const a = 1;</script>\n", .html)
    #expect(lines[0].contains(StyledText("color", .property)))
    #expect(lines[1].contains(StyledText("const", .keyword)))
  }

  @Test func jsDocIsInjectedIntoJavaScriptComments() throws {
    let lines = try styledLines("/**\n * @param {string} name\n */\nfunction f(name) {}\n", .javascript)
    #expect(lines[1].contains { $0.text == "@param" && $0.style == .keyword })
  }

  @Test func regexLiteralsAreInjected() throws {
    let line = try styledLines("const r = /a+b/;\n", .javascript)[0]
    #expect(line.contains { $0.text == "+" && $0.style != .stringSpecial })
  }

  @Test func injectionDepthIsLimited() throws {
    let text = "```js\n/** @param {string} a */\nf(a)\n```\n"
    var shallow = HighlightOptions()
    shallow.maxInjectionDepth = 1
    let support = try #require(LanguageRegistry.shared.support(for: .markdown))
    let limited = try Highlighter().highlight(content(text), support: support, options: shallow)
    let full = try highlight(text, .markdown)
    // Depth 1 colours the fenced JavaScript but not the JSDoc inside it.
    #expect(limited.runs(line: 2).count < full.runs(line: 2).count)
    #expect(!limited.runs(line: 3).isEmpty)
  }
}

@Suite struct RunsTests {
  func flatten(_ spans: [Span]) -> [Segment] {
    var spans = spans
    return Runs.flatten(&spans)
  }

  @Test func innerCapturesWinOverOuterOnes() {
    let segments = flatten([
      Span(start: 0, end: 10, depth: 0, pattern: 5, style: .string),
      Span(start: 3, end: 5, depth: 0, pattern: 1, style: .stringEscape),
    ])
    #expect(segments == [
      Segment(start: 0, end: 3, style: .string), Segment(start: 3, end: 5, style: .stringEscape),
      Segment(start: 5, end: 10, style: .string),
    ])
  }

  @Test func theLastPatternWinsForTheSameRange() {
    let segments = flatten([
      Span(start: 0, end: 3, depth: 0, pattern: 9, style: .constructor),
      Span(start: 0, end: 3, depth: 0, pattern: 1, style: .variable),
    ])
    #expect(segments == [Segment(start: 0, end: 3, style: .constructor)])
  }

  @Test func anInjectedLayerWinsOverItsParent() {
    let segments = flatten([
      Span(start: 0, end: 4, depth: 1, pattern: 0, style: .keyword),
      Span(start: 0, end: 4, depth: 0, pattern: 50, style: .comment),
    ])
    #expect(segments == [Segment(start: 0, end: 4, style: .keyword)])
  }

  @Test func plainHidesAnOuterCapture() {
    let segments = flatten([
      Span(start: 0, end: 10, depth: 0, pattern: 0, style: .string),
      Span(start: 2, end: 4, depth: 0, pattern: 1, style: .plain),
    ])
    #expect(segments == [Segment(start: 0, end: 2, style: .string), Segment(start: 4, end: 10, style: .string)])
  }

  @Test func adjacentSegmentsOfOneStyleMerge() {
    let segments = flatten([
      Span(start: 0, end: 2, depth: 0, pattern: 0, style: .comment),
      Span(start: 2, end: 5, depth: 0, pattern: 0, style: .comment),
    ])
    #expect(segments == [Segment(start: 0, end: 5, style: .comment)])
  }

  @Test func aCaptureCrossingItsParentIsClamped() {
    let segments = flatten([
      Span(start: 0, end: 5, depth: 0, pattern: 0, style: .string),
      Span(start: 3, end: 8, depth: 0, pattern: 1, style: .number),
    ])
    #expect(segments == [Segment(start: 0, end: 3, style: .string), Segment(start: 3, end: 5, style: .number)])
  }

  @Test func segmentsSplitIntoLinesInUTF16() {
    // Bytes: a 0, é 1–2, 😀 3–6, b 7, \r 8, \n 9, c 10, d 11, \n 12. "😀" is two UTF-16 units.
    let file = content("aé😀b\r\ncd\n")
    let text = Runs.highlightedText(
      [Segment(start: 1, end: 7, style: .string), Segment(start: 7, end: 12, style: .comment)], content: file)
    // The comment starts at "b" and runs over the line ending, which is never coloured.
    #expect(Array(text.runs(line: 1)) == [
      StyleRun(start: 1, length: 3, style: .string), StyleRun(start: 4, length: 1, style: .comment),
    ])
    #expect(Array(text.runs(line: 2)) == [StyleRun(start: 0, length: 2, style: .comment)])
  }
}

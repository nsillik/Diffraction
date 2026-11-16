import Foundation
import Testing

@testable import ReviewUI

@Suite struct MarkdownContentTests {
  @Test func paragraphsAndInlineStyles() throws {
    let content = MarkdownContent(parsing: "Use *this* and **that**, not ~~those~~ or `code`.\nSame paragraph.\n\nNext.")

    #expect(content.blocks.count == 2)
    guard case let .paragraph(text) = content.blocks[0] else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(String(text.characters) == "Use this and that, not those or code.\nSame paragraph.")
    let intents = text.runs.compactMap { run in run.inlinePresentationIntent.map { (String(text[run.range].characters), $0) } }
    #expect(intents.contains { $0 == ("this", .emphasized) })
    #expect(intents.contains { $0 == ("that", .stronglyEmphasized) })
    #expect(intents.contains { $0 == ("those", .strikethrough) })
    #expect(intents.contains { $0 == ("code", .code) })
  }

  @Test func codeBlocksKeepTheirText() {
    let content = MarkdownContent(parsing: "```swift\nlet a = 1\n  let b = 2\n```")
    #expect(content.blocks == [.code(language: "swift", text: "let a = 1\n  let b = 2")])
  }

  @Test func listsQuotesAndTasks() {
    let content = MarkdownContent(parsing: "3. three\n4. four\n\n- [x] done\n- [ ] todo\n\n> quoted\n> more")

    guard case let .list(ordered) = content.blocks[0], case let .list(tasks) = content.blocks[1],
      case let .quote(quoted) = content.blocks[2]
    else {
      Issue.record("Unexpected blocks: \(content.blocks)")
      return
    }
    #expect(ordered.ordered && ordered.start == 3 && ordered.items.count == 2)
    #expect(!tasks.ordered && tasks.items.map(\.checked) == [true, false])
    #expect(quoted.map(\.plainText) == ["quoted\nmore"])
  }

  @Test func htmlIsShownAsText() {
    let content = MarkdownContent(parsing: "<script>alert(1)</script>\n\nInline <b>bold</b> here.")

    #expect(content.blocks.first == .code(language: "html", text: "<script>alert(1)</script>"))
    #expect(content.blocks.last?.plainText == "Inline <b>bold</b> here.")
  }

  @Test func imagesAreNeverLoaded() throws {
    let content = MarkdownContent(parsing: "See ![a chart](https://example.com/track.png).")
    guard case let .paragraph(text) = try #require(content.blocks.first) else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(String(text.characters) == "See [a chart] (https://example.com/track.png).")
    #expect(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
  }

  @Test func linksShowTheirAddressAndOnlyWebLinksOpen() throws {
    let content = MarkdownContent(
      parsing: "[docs](https://example.com/docs) [https://a.example](https://a.example) [run](file:///etc/passwd) [x](javascript:alert(1))")
    guard case let .paragraph(text) = try #require(content.blocks.first) else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(
      String(text.characters)
        == "docs (https://example.com/docs) https://a.example run (file:///etc/passwd) x (javascript:alert(1))")
    let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0.absoluteString) } }
    #expect(links.map(\.0) == ["docs", "https://a.example"])
    #expect(links.map(\.1) == ["https://example.com/docs", "https://a.example"])
    #expect(MarkdownContent.openableURL("HTTPS://example.com") != nil)
    #expect(MarkdownContent.openableURL("mailto:a@b.c") == nil)
    #expect(MarkdownContent.openableURL("https:///nohost") == nil)
  }

  @Test func tablesAndHeadings() {
    let content = MarkdownContent(parsing: "## Plan\n\n| a | b |\n|---|---|\n| 1 | 2 |")
    #expect(content.blocks.first.map { if case .heading(2, _) = $0 { true } else { false } } == true)
    guard case let .table(table) = content.blocks.last else {
      Issue.record("Expected a table")
      return
    }
    #expect(table.header.map { String($0.characters) } == ["a", "b"])
    #expect(table.rows.map { $0.map { String($0.characters) } } == [["1", "2"]])
  }

  @Test func deepNestingIsFlattened() {
    let nested = (1...12).map { String(repeating: "  ", count: $0 - 1) + "- level \($0)" }.joined(separator: "\n")
    let content = MarkdownContent(parsing: nested)
    #expect(content.plainText.contains("level 12"))
    var depth = 0
    var blocks = content.blocks
    while case let .list(list)? = blocks.first, let item = list.items.first {
      depth += 1
      blocks = Array(item.blocks.dropFirst())
    }
    #expect(depth <= MarkdownContent.maximumDepth)
  }

  /// Text that would make the parser recurse thousands of levels deep is shown as plain text, unparsed.
  /// Each of these crashed the app before the limits on inline openers (the review of pull request 12).
  static let hostile: [String] = {
    let quotes: String = String(repeating: ">", count: 50_000) + " deep"
    let lists: String = String(repeating: "- ", count: 5_000) + "deep"
    let brackets: String = String(repeating: "[", count: 20_000) + "deep"
    let underscores: String = "*a " + String(repeating: "_", count: 10_000)
    let emphasis: String = "Done. " + String(repeating: "*a _a ", count: 2_000) + String(repeating: "a_ a* ", count: 2_000)
    let strikes: String = String(repeating: "~~a ", count: 4_000) + String(repeating: "a~~ ", count: 4_000)
    let images: String = String(repeating: "![a", count: 8_000) + String(repeating: "](u)", count: 8_000)
    return [quotes, lists, brackets, underscores, emphasis, strikes, images]
  }()

  static let deepestAllowed: [String] = {
    let emphasis: String = String(repeating: "*a _a ", count: 499) + String(repeating: "a_ a* ", count: 499)
    let strikes: String = String(repeating: "~~a ", count: 499) + String(repeating: "a~~ ", count: 499)
    let images: String = String(repeating: "![a", count: 1_990) + String(repeating: "](u)", count: 1_990)
    return [emphasis, strikes, images]
  }()

  @Test(arguments: hostile)
  func hostileNestingIsNotParsed(text: String) async {
    let content = await MarkdownContent.parse(text)
    #expect(content.blocks == [.paragraph(AttributedString(text))])
  }

  /// The deepest nesting the limits let through parses on the parser's own thread.
  @Test(arguments: deepestAllowed)
  func theDeepestAllowedNestingParses(text: String) async {
    #expect(MarkdownContent.isSafeToParse(text))
    let content = await MarkdownContent.parse(text)
    #expect(content.blocks.count == 1)
    #expect(content.blocks != [.paragraph(AttributedString(text))])
  }

  /// Openers count inside code too: a line that only looks like a fence must not hide nesting (the second
  /// review of pull request 12).
  @Test(arguments: ["```x`\n", "    ```\n", "<div>\n```\n", "```python\n"])
  func openersCountEvenAfterWhatLooksLikeAFence(prefix: String) async {
    let text = prefix + String(repeating: "*a _a ", count: 2_000) + String(repeating: "a_ a* ", count: 2_000)
    #expect(!MarkdownContent.isSafeToParse(text))
    let content = await MarkdownContent.parse(text)
    #expect(content.blocks == [.paragraph(AttributedString(text))])
  }

  @Test func ordinaryCodeStaysUnderTheLimit() {
    let code = "```python\n" + String(repeating: "snake_case_name = other_name_here\n", count: 300) + "```\n"
    #expect(MarkdownContent.isSafeToParse("Here:\n\n" + code))
  }

  @Test func directionControlsInAddressesAreWrittenOut() throws {
    let content = MarkdownContent(parsing: "[docs](https://good.example/\u{202E}gpj.exe)")
    guard case let .paragraph(text) = try #require(content.blocks.first) else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(String(text.characters) == "docs (https://good.example/\\u{202E}gpj.exe)")
  }

  @MainActor
  @Test func theCacheParsesEachTextOnce() async {
    let cache = MarkdownCache()
    let first = await cache.parse("**bold**")
    #expect(cache.content(for: "**bold**") == first)
    #expect(await cache.parse("**bold**") == first)
    for index in 0...MarkdownCache.limit { _ = await cache.parse("text \(index)") }
    #expect(cache.count == MarkdownCache.limit)
    #expect(cache.content(for: "**bold**") == nil)
  }

  @Test func ordinaryRulesAndUnderlinesStillParse() {
    let text = "Above\n\n" + String(repeating: "_", count: 80) + "\n\n* * *\n\n" + String(repeating: "-", count: 40)
    let content = MarkdownContent(parsing: text)
    #expect(content.blocks.contains(.rule))
  }
}

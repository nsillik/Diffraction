import Foundation
import Git
import Testing

@testable import Highlighting

@Suite struct HighlighterTests {
  @Test func lineCountMatchesFileContent() throws {
    for text in ["", "let a = 1", "let a = 1\n", "let a = 1\n\n", "a\r\nb\r\n"] {
      #expect(try highlight(text, .swift).lineCount == content(text).lineCount, "\(text.debugDescription)")
    }
  }

  @Test func coloursKeywordsStringsAndComments() throws {
    let line = try styledLines("let s = \"hi\" // note\n", .swift)[0]
    #expect(line.contains(StyledText("let", .keyword)))
    #expect(line.contains(StyledText("\"hi\"", .string)))
    #expect(line.contains(StyledText("// note", .comment)))
  }

  @Test func colourIsKeptAcrossLinesOfAMultiLineComment() throws {
    let lines = try styledLines("/*\n one\n two\n*/\nlet x = 1\n", .typescript)
    for index in 0..<4 {
      #expect(!lines[index].isEmpty && lines[index].allSatisfy { $0.style == .comment }, "line \(index + 1)")
    }
    #expect(lines[4].contains(StyledText("let", .keyword)))
  }

  @Test func offsetsCountUTF16Units() throws {
    // "😀" is 4 UTF-8 bytes and 2 UTF-16 units. "é" is 2 bytes and 1 unit.
    let line = try styledLines("let é = \"😀\" // ü\n", .swift)[0]
    #expect(line.contains(StyledText("\"😀\"", .string)))
    #expect(line.contains(StyledText("// ü", .comment)))
  }

  @Test func crlfColoursLikeLF() throws {
    let lf = "func f() {\n  return \"a\" // c\n}\n"
    let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")
    #expect(try highlight(crlf, .swift) == highlight(lf, .swift))
  }

  @Test func runsNeverCoverLineEndings() throws {
    let text = "/* a\r\n b */\r\nlet x = \"y\"\r\n"
    let highlighted = try highlight(text, .typescript)
    let file = content(text)
    for line in 1...file.lineCount {
      let length = file.line(line).utf16.count
      #expect(highlighted.runs(line: line).allSatisfy { Int($0.end) <= length && $0.length > 0 })
    }
  }

  /// tree-sitter-highlight 0.27 lets the last matching pattern win for a node, and upstream queries rely on it.
  @Test func lastMatchingPatternWins() throws {
    // JavaScript: `(identifier) @variable` comes first, the capitalised-constructor rule later.
    #expect(try style(of: "Foo", in: "const a = Foo;\n", .javascript) == .constructor)
    // Python: `print` is a built-in function by a later pattern than `(identifier) @variable`.
    #expect(try style(of: "print", in: "print(x)\n", .python) == .functionBuiltin)
  }

  /// TypeScript's queries are JavaScript's followed by TypeScript's, so TypeScript's specific rules win.
  @Test func typeScriptRulesFollowJavaScriptRules() throws {
    let text = "function greet(person: string): Greeting { return person }\n"
    #expect(try style(of: "person", in: text, .typescript) == .parameter)
    #expect(try style(of: "string", in: text, .typescript) == .typeBuiltin)
    #expect(try style(of: "Greeting", in: text, .typescript) == .type)
  }

  /// TypeScript's capitalised-identifier rule would otherwise colour constants, values, and functions as
  /// types. The local override in Packages/Grammars/LocalQueries/typescript makes TypeScript colour them as
  /// JavaScript does.
  @Test(arguments: [LanguageID.typescript, .tsx])
  func typeScriptColoursIdentifiersLikeJavaScript(_ language: LanguageID) throws {
    let text = """
      const MAX_SIZE = 10;
      const area = Math.max(MAX_SIZE, 2);
      function Widget() { return new Widget(); }
      function widget() { return widget(); }
      const { LIMIT } = config;

      """
    #expect(try styledLines(text, language) == styledLines(text, .javascript))
    #expect(try style(of: "MAX_SIZE", in: text, language) == .constant)
    #expect(try style(of: "Math", in: text, language) == .constructor)
    #expect(try style(of: "Widget", in: text, language) == .constructor)
    #expect(try style(of: "widget", in: text, language) == .function)
    #expect(try style(of: "LIMIT", in: text, language) == .constant)
  }

  @Test func syntaxErrorsStayLocal() throws {
    let text = "func broken( {\nlet ok = \"fine\"\n"
    #expect(try styledLines(text, .swift)[1].contains(StyledText("\"fine\"", .string)))
  }

  @Test func unsupportedLanguagesArePlain() {
    let request = HighlightRequest(content: content("a\nb\n"), language: LanguageID("cobol"))
    let result = Highlighter().result(for: request, options: HighlightOptions())
    #expect(result?.outcome == .unsupportedLanguage)
    #expect(result?.text == .plain(lineCount: 2))
    let none = Highlighter().result(for: HighlightRequest(content: content("a\n"), language: nil), options: .init())
    #expect(none?.outcome == .unsupportedLanguage)
  }

  struct Sample: Sendable, CustomTestStringConvertible {
    var language: LanguageID
    var text: String
    var token: String
    var style: HighlightStyle

    init(_ language: LanguageID, _ text: String, token: String, _ style: HighlightStyle) {
      self.language = language
      self.text = text
      self.token = token
      self.style = style
    }

    var testDescription: String { language.rawValue }
  }

  static let samples: [Sample] = [
    Sample(.bash, "# note\necho \"hi\"\n", token: "# note", .comment),
    Sample(.c, "int main(void) { return 0; } // c\n", token: "return", .keyword),
    Sample(.cpp, "class A { public: int x; };\n", token: "class", .keyword),
    Sample(.css, "p { color: red; }\n", token: "color", .property),
    Sample(.diff, "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n", token: "new", .inserted),
    Sample(.dockerfile, "FROM alpine\nRUN echo hi\n", token: "FROM", .keyword),
    Sample(.go, "package main\nfunc main() {}\n", token: "package", .keyword),
    Sample(.html, "<p class=\"a\">hi</p>\n", token: "p", .tag),
    Sample(.java, "class A { void f() { return; } }\n", token: "class", .keyword),
    Sample(.javascript, "const a = 1; // c\n", token: "const", .keyword),
    Sample(.json, "{\"a\": 1}\n", token: "1", .number),
    Sample(.kotlin, "fun main() { val x = 1 }\n", token: "fun", .keyword),
    Sample(.lua, "local x = 1 -- c\n", token: "local", .keyword),
    Sample(.make, "all:\n\techo hi\n", token: "all", .constant),
    Sample(.markdown, "# Title\n", token: "Title", .heading),
    Sample(.python, "def f():\n    return 1\n", token: "def", .keyword),
    Sample(.ruby, "def f\n  1\nend\n", token: "def", .keyword),
    Sample(.rust, "fn main() { let x = 1; }\n", token: "fn", .keyword),
    Sample(.swift, "struct A { let b = 1 }\n", token: "struct", .keyword),
    Sample(.toml, "[a]\nb = \"c\"\n", token: "\"c\"", .string),
    Sample(.tsx, "const a = <div />;\n", token: "div", .tag),
    Sample(.typescript, "interface A { b: number }\n", token: "interface", .keyword),
    Sample(.xml, "<a b=\"c\"/>\n", token: "a", .tag),
    Sample(.yaml, "a: 1 # c\n", token: "# c", .comment),
  ]

  /// One sample per grammar, with a token each grammar's queries must colour.
  @Test(arguments: samples)
  func everyFileLanguageColoursASample(_ sample: Sample) throws {
    let lines = try styledLines(sample.text, sample.language)
    let found = lines.joined().first { $0.text == sample.token }
    #expect(found?.style == sample.style, "\(sample.language): \(lines)")
  }

  @Test func everyGrammarHasCompilingQueriesWithKnownPredicates() throws {
    for name in Grammar.loaders.keys.sorted() {
      let support = try #require(LanguageRegistry.shared.support(for: LanguageID(name)), "\(name)")
      for query in [support.highlights, support.injections].compactMap(\.self) {
        #expect(query.disabledPatterns.isEmpty, "\(name): regexes that do not compile: \(query.disabledPatterns)")
        // Predicates the wrapper does not evaluate. A new one in an upstream query must be looked at.
        #expect(query.ignoredPredicates.isSubset(of: ["is-not?", "offset!"]), "\(name): \(query.ignoredPredicates)")
      }
    }
  }
}

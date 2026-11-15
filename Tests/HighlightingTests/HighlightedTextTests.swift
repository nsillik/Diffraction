import Foundation
import Git
import Testing

@testable import Highlighting

@Suite struct HighlightedTextTests {
  @Test func looksUpRunsByLine() {
    let text = HighlightedText(lines: [
      [StyleRun(start: 0, length: 6, style: .keyword)],
      [],
      [StyleRun(start: 0, length: 3, style: .keyword), StyleRun(start: 4, length: 4, style: .type)],
    ])
    #expect(text.lineCount == 3)
    #expect(text.runCount == 3)
    #expect(Array(text.runs(line: 1)) == [StyleRun(start: 0, length: 6, style: .keyword)])
    #expect(text.runs(line: 2).isEmpty)
    #expect(text.runs(line: 3).map(\.style) == [.keyword, .type])
    #expect(text.runs(line: 0).isEmpty)
    #expect(text.runs(line: 4).isEmpty)
    #expect(text.runs(line: 3, overlapping: 5..<6).map(\.style) == [.type])
    #expect(text.runs(line: 3, overlapping: 3..<4).isEmpty)
  }

  @Test func plainHasNoRuns() {
    let text = HighlightedText.plain(lineCount: 5)
    #expect(text.lineCount == 5)
    #expect((1...5).allSatisfy { text.runs(line: $0).isEmpty })
  }

  @Test func previewClientColoursSampleFiles() async throws {
    let client = HighlightClient.preview
    let file = try #require(SampleDiff.document.files.first { $0.path == "Sources/Store/Cart.swift" })
    let content = try SampleDiff.content(file, side: .new)
    let language = client.language(file.path, content.line(1))
    #expect(language == LanguageID("swift"))
    let request = HighlightRequest(content: content, language: language)

    var results: [HighlightResult] = []
    for await result in client.highlight([request]) { results.append(result) }
    let result = try #require(results.first)
    #expect(results.count == 1)
    #expect(result.key == HighlightKey(content: content.id, language: language))
    #expect(result.outcome == .highlighted)
    #expect(result.text.lineCount == content.lineCount)
    // "import Foundation": a keyword then a type.
    #expect(result.text.runs(line: 1).map(\.style) == [.keyword, .type])
    // Every run lies inside its line.
    for line in 1...content.lineCount {
      let length = content.line(line).utf16.count
      #expect(result.text.runs(line: line).allSatisfy { Int($0.end) <= length })
    }
  }

  @Test func previewClientLeavesUnknownLanguagesPlain() async {
    let content = FileContent(id: ObjectID(String(repeating: "d", count: 40)), utf8: Array("a\nb\n".utf8))
    let request = HighlightRequest(content: content, language: nil)
    var outcomes: [HighlightResult.Outcome] = []
    for await result in HighlightClient.preview.highlight([request]) { outcomes.append(result.outcome) }
    #expect(outcomes == [.unsupportedLanguage])
  }
}

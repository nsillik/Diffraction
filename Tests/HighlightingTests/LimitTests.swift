import Foundation
import Git
import Testing

@testable import Highlighting

/// The CPU-time limit, cancellation, and the spike's hostile inputs. Grammar code runs in-process on
/// untrusted input, so none of these may hang or crash.
@Suite struct LimitTests {
  @Test func theLimitCountsThreadCPUTimeNotWallTime() {
    let budget = Budget(cpuLimit: .milliseconds(20))
    // Sleeping uses wall time but almost no CPU time.
    Thread.sleep(forTimeInterval: 0.1)
    #expect(!budget.shouldStop())
    let start = Date()
    var spins = 0
    while !budget.shouldStop(), Date().timeIntervalSince(start) < 10 { spins &+= 1 }
    #expect(budget.stop == .timedOut)
  }

  @Test func noLimitNeverStops() {
    let budget = Budget(cpuLimit: nil)
    #expect(!budget.shouldStop())
  }

  struct Input: Sendable, CustomTestStringConvertible {
    var name: String
    var language: LanguageID
    var text: String
    var testDescription: String { name }
  }

  static let hostile: [Input] = [
    Input(name: "JavaScript, 200,000 unclosed [", language: .javascript, text: String(repeating: "[", count: 200_000)),
    Input(
      name: "C++, 30,000 nested template arguments", language: .cpp,
      text: "template<" + String(repeating: "A<", count: 30_000) + "int" + String(repeating: ">", count: 30_000)
        + "> x;\n"),
    Input(
      name: "Markdown, a 1.2 MB line of unmatched emphasis", language: .markdown,
      text: String(repeating: "*_", count: 600_000)),
    Input(
      name: "JSON, 10 MB on one line", language: .json,
      text: "[" + String(repeating: "123456789,", count: 1_000_000) + "0]"),
  ]

  /// Each input took seconds or more without a limit in the spike. With a limit, each stops shortly after it.
  @Test(arguments: hostile)
  func hostileInputStopsAtTheLimit(_ input: Input) {
    var options = HighlightOptions()
    options.cpuLimit = .milliseconds(100)
    let request = HighlightRequest(content: content(input.text), language: input.language)
    let clock = ContinuousClock()
    var result: HighlightResult?
    let elapsed = clock.measure { result = Highlighter().result(for: request, options: options) }
    #expect(result?.outcome == .timedOut, "\(input.name)")
    #expect(result?.text == .plain(lineCount: request.content.lineCount))
    // The limit is CPU time; allow for the parts that do not check it, and for Thread Sanitizer.
    #expect(elapsed < .seconds(5), "\(input.name) took \(elapsed)")
  }

  static let deep: [Input] = [
    Input(
      name: "Python, 100,000 nested parentheses", language: .python,
      text: "x = " + String(repeating: "(", count: 100_000) + String(repeating: ")", count: 100_000) + "\n"),
    Input(
      name: "Bash, 20,000 heredocs", language: .bash,
      text: (0..<20_000).map { "cat <<EOF\nline $\($0)\nEOF\n" }.joined()),
  ]

  /// These finished quickly in the spike, and must still finish, uncrashed, with the default limit.
  @Test(arguments: deep)
  func deepButFiniteInputFinishes(_ input: Input) {
    let request = HighlightRequest(content: content(input.text), language: input.language)
    let result = Highlighter().result(for: request, options: HighlightOptions())
    #expect(result?.outcome == .highlighted || result?.outcome == .timedOut, "\(input.name)")
  }

  /// Before the vendored patch, this input made the YAML scanner write past Tree-sitter's 1,024-byte
  /// serialisation buffer, which core's assertion turned into a crash of the whole process. The scanner
  /// writes 10 bytes plus 4 per nesting level, so it overflows from about 254 levels. 600 levels keep the
  /// file small, and no limit means the scanner always reaches that depth.
  @Test func deeplyNestedYAMLDoesNotCrash() {
    let text = (0..<600).map { String(repeating: "  ", count: $0) + "k\($0):" }.joined(separator: "\n")
    var options = HighlightOptions()
    options.cpuLimit = nil
    let request = HighlightRequest(content: content(text), language: .yaml)
    let result = Highlighter().result(for: request, options: options)
    #expect(result?.outcome == .highlighted)
    #expect(result?.text.runs(line: 600).isEmpty == false)
  }

  @Test func cancellingTheTaskStopsAHighlight() async throws {
    var options = HighlightOptions()
    options.cpuLimit = nil
    let request = HighlightRequest(content: content(String(repeating: "[", count: 400_000)), language: .javascript)
    let task = Task.detached { Highlighter().result(for: request, options: options) }
    try await Task.sleep(for: .milliseconds(50))
    let clock = ContinuousClock()
    let start = clock.now
    task.cancel()
    let result = await task.value
    #expect(result == nil)
    #expect(clock.now - start < .seconds(2))
  }

  @Test func aHighlighterIsReusableAfterAStop() throws {
    var options = HighlightOptions()
    options.cpuLimit = .milliseconds(20)
    let highlighter = Highlighter()
    let hostile = HighlightRequest(content: content(String(repeating: "[", count: 200_000)), language: .javascript)
    #expect(highlighter.result(for: hostile, options: options)?.outcome == .timedOut)
    let honest = HighlightRequest(content: content("const a = 1;\n"), language: .javascript)
    let result = highlighter.result(for: honest, options: HighlightOptions())
    #expect(result?.outcome == .highlighted)
    #expect(result?.text.runs(line: 1).first?.style == .keyword)
  }
}

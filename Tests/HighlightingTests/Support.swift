import CryptoKit
import Foundation
import Git
import Testing

@testable import Highlighting

/// File content with a made-up blob id derived from the text.
func content(_ text: String) -> FileContent {
  let digest = Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  return FileContent(id: ObjectID(digest), utf8: Array(text.utf8))
}

/// Highlights text with a fresh highlighter. Fails the test if the language has no support.
func highlight(
  _ text: String, _ language: LanguageID, options: HighlightOptions = HighlightOptions()
) throws -> HighlightedText {
  let support = try #require(LanguageRegistry.shared.support(for: language))
  return try Highlighter().highlight(content(text), support: support, options: options)
}

/// Every line's runs as text and style. Index 0 is line 1.
func styledLines(_ text: String, _ language: LanguageID) throws -> [[StyledText]] {
  let highlighted = try highlight(text, language)
  let file = content(text)
  return (0..<file.lineCount).map { index in
    let units = Array(file.line(index + 1).utf16)
    return highlighted.runs(line: index + 1).map { run in
      StyledText(String(decoding: units[Int(run.start)..<Int(run.end)], as: UTF16.self), run.style)
    }
  }
}

/// The style of the first run whose text is exactly `word`, or nil if no run is.
func style(of word: String, in text: String, _ language: LanguageID) throws -> HighlightStyle? {
  try styledLines(text, language).joined().first { $0.text == word }?.style
}

struct StyledText: Equatable, CustomStringConvertible {
  var text: String
  var style: HighlightStyle

  init(_ text: String, _ style: HighlightStyle) {
    self.text = text
    self.style = style
  }

  var description: String { "\(text)=\(style)" }
}

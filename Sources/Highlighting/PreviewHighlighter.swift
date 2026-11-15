import Foundation
import Git

/// A pattern-based stand-in for the Tree-sitter highlighter, for previews and view work.
///
/// It colours line by line, so multi-line strings and comments are wrong. That is acceptable for a preview.
enum PreviewHighlighter {
  static let swift = LanguageID("swift")
  static let markdown = LanguageID("markdown")
  static let shell = LanguageID("bash")

  static func language(path: String) -> LanguageID? {
    switch (path as NSString).pathExtension.lowercased() {
    case "swift": swift
    case "md", "markdown": markdown
    case "sh", "bash", "zsh": shell
    default: nil
    }
  }

  static func highlight(_ request: HighlightRequest) -> HighlightResult {
    let content = request.content
    guard let language = request.key.language else {
      return HighlightResult(
        key: request.key, text: .plain(lineCount: content.lineCount), outcome: .unsupportedLanguage)
    }
    var lines: [[StyleRun]] = []
    lines.reserveCapacity(content.lineCount)
    for number in stride(from: 1, through: content.lineCount, by: 1) {
      let units = Array(content.line(number).utf16)
      lines.append(language == markdown ? markdownRuns(units) : codeRuns(units, language: language))
    }
    return HighlightResult(key: request.key, text: HighlightedText(lines: lines), outcome: .highlighted)
  }

  private static func ascii(_ scalar: Unicode.Scalar) -> UInt16 { UInt16(scalar.value) }

  private static let keywords: Set<String> = [
    "import", "struct", "enum", "class", "func", "var", "let", "if", "else", "guard", "return", "case", "switch",
    "for", "in", "while", "static", "private", "public", "mutating", "throws", "try", "await", "async", "where",
    "self", "nil", "true", "false", "typealias", "extension", "protocol", "init", "set", "default", "do",
  ]

  private static func markdownRuns(_ units: [UInt16]) -> [StyleRun] {
    guard let first = units.first else { return [] }
    if first == ascii("#") { return [StyleRun(start: 0, length: UInt32(units.count), style: .heading)] }
    if first == ascii("-") { return [StyleRun(start: 0, length: 1, style: .listMarker)] }
    return []
  }

  private static func codeRuns(_ units: [UInt16], language: LanguageID) -> [StyleRun] {
    var runs: [StyleRun] = []
    var index = 0
    func add(_ start: Int, _ end: Int, _ style: HighlightStyle) {
      runs.append(StyleRun(start: UInt32(start), length: UInt32(end - start), style: style))
    }
    func isIdentifier(_ unit: UInt16) -> Bool {
      unit == ascii("_") || (unit < 128 && Character(Unicode.Scalar(UInt8(unit))).isLetter)
        || (unit >= 48 && unit <= 57)
    }
    let commentStart: [UInt16] = language == shell ? [ascii("#")] : Array("//".utf16)
    while index < units.count {
      let unit = units[index]
      if units[index...].starts(with: commentStart) {
        add(index, units.count, .comment)
        break
      }
      if unit == ascii("\"") {
        var end = index + 1
        while end < units.count, units[end] != ascii("\"") {
          end += units[end] == ascii("\\") ? 2 : 1
        }
        end = min(end + 1, units.count)
        add(index, end, .string)
        index = end
      } else if unit >= 48, unit <= 57 {
        var end = index + 1
        while end < units.count, (units[end] >= 48 && units[end] <= 57) || units[end] == ascii(".") { end += 1 }
        add(index, end, .number)
        index = end
      } else if isIdentifier(unit) {
        var end = index + 1
        while end < units.count, isIdentifier(units[end]) { end += 1 }
        let word = String(decoding: units[index..<end], as: UTF16.self)
        if keywords.contains(word) {
          add(index, end, .keyword)
        } else if let first = word.first, first.isUppercase {
          add(index, end, .type)
        }
        index = end
      } else {
        index += 1
      }
    }
    return runs
  }
}

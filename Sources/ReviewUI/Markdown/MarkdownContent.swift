import Foundation
import Markdown

/// A comment or reply, parsed as Markdown into the blocks the thread view draws.
///
/// Comment text comes from agents and is untrusted (see docs/agentic-features.md, "Comments"):
///
/// - Nothing is rendered as HTML. HTML blocks and inline HTML are shown as their source text.
/// - Images are never loaded. An image shows its description and its address as text.
/// - A link keeps its text, and its address is shown after it when the two differ, so a link cannot pass
///   for another. Only `http` and `https` links are clickable.
/// - A single newline breaks the line, as GitHub comments do, rather than joining lines as CommonMark does.
/// - Deep nesting is flattened, and text that could make the parser recurse too deeply is shown as plain text.
///
/// The parser converts nested nodes recursively, so nesting is bounded twice: text with more inline openers
/// than any real comment has is not parsed, and parsing runs on its own thread with a large stack (see
/// ``parse(_:)``). Parse with ``parse(_:)``, never on the main actor.
nonisolated public struct MarkdownContent: Hashable, Sendable {
  public var blocks: [MarkdownBlock]

  public init(blocks: [MarkdownBlock]) {
    self.blocks = blocks
  }

  /// Parses `text`. Never fails: anything the renderer does not draw becomes text.
  public init(parsing text: String) {
    guard MarkdownContent.isSafeToParse(text) else {
      self.blocks = [.paragraph(AttributedString(text))]
      return
    }
    let builder = Builder()
    self.blocks = builder.blocks(Document(parsing: text).children, depth: 0)
  }

  /// Plain text of everything, for accessibility and tests.
  public var plainText: String {
    blocks.map(\.plainText).joined(separator: "\n\n")
  }

  /// The first line with text, with its inline styles, such as code, for a one-line preview.
  public var firstLine: AttributedString {
    blocks.lazy.compactMap(\.firstLine).first ?? AttributedString()
  }

  // MARK: Limits

  /// Blocks nested deeper than this are drawn as plain text inside their parent.
  static let maximumDepth = 8
  /// Longer text is drawn as plain text, unparsed.
  static let maximumParsedBytes = 256 * 1024
  /// A line with more container markers than this at its start is not parsed, because the parser converts
  /// nested blocks recursively.
  static let maximumLeadingMarkers = 32
  /// More inline openers than this, `*`, `_`, `~`, and `[`, anywhere in the text, is not parsed. Nested
  /// inlines need openers, so this bounds nesting near 1,000 levels; 2,000 overflowed an 8 MB stack.
  static let maximumInlineOpeners = 2_000
  /// The stack of the thread that parses. Only the pages used are committed.
  static let parserStackBytes = 64 << 20

  static func isSafeToParse(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    guard bytes.count <= maximumParsedBytes else { return false }
    // Openers count everywhere, code included. Deciding what is code means parsing, and a line that only
    // looks like a fence would let nesting through uncounted.
    var openers = 0
    for byte in bytes
    where byte == UInt8(ascii: "*") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "~") || byte == UInt8(ascii: "[")
    {
      openers += 1
      if openers > maximumInlineOpeners { return false }
    }
    var index = 0
    while index < bytes.count {
      if leadingMarkers(bytes, from: &index) > maximumLeadingMarkers { return false }
      while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
      index += 1
    }
    return true
  }

  /// Parses `text` on a thread of its own, with a stack large enough for the deepest text that passes the
  /// limits, so untrusted text cannot overflow the caller's stack.
  public static func parse(_ text: String) async -> MarkdownContent {
    await withCheckedContinuation { continuation in
      let thread = Thread {
        continuation.resume(returning: MarkdownContent(parsing: text))
      }
      thread.stackSize = parserStackBytes
      thread.qualityOfService = .userInitiated
      thread.name = "dev.diffraction.markdown"
      thread.start()
    }
  }

  /// Counts the block quote and list markers that open the line at `index`, and moves past them.
  private static func leadingMarkers(_ bytes: [UInt8], from index: inout Int) -> Int {
    func isSpace(_ i: Int) -> Bool { i < bytes.count && (bytes[i] == 0x20 || bytes[i] == 0x09) }
    var count = 0
    while index < bytes.count {
      if isSpace(index) {
        index += 1
      } else if bytes[index] == UInt8(ascii: ">") {
        count += 1
        index += 1
      } else if [UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "*")].contains(bytes[index]), isSpace(index + 1) {
        count += 1
        index += 2
      } else if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
        var end = index
        while end < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[end]) { end += 1 }
        guard end < bytes.count, bytes[end] == UInt8(ascii: ".") || bytes[end] == UInt8(ascii: ")"), isSpace(end + 1)
        else { return count }
        count += 1
        index = end + 2
      } else {
        return count
      }
    }
    return count
  }

  // MARK: Building

  private struct Builder {
    func blocks(_ children: some Sequence<Markup>, depth: Int) -> [MarkdownBlock] {
      children.compactMap { block($0, depth: depth) }
    }

    func block(_ markup: Markup, depth: Int) -> MarkdownBlock? {
      if depth >= MarkdownContent.maximumDepth {
        return .paragraph(AttributedString(markup.format().trimmingCharacters(in: .newlines)))
      }
      switch markup {
      case let paragraph as Paragraph:
        return .paragraph(inlines(paragraph.children))
      case let heading as Heading:
        return .heading(level: heading.level, inlines(heading.children))
      case let code as CodeBlock:
        return .code(language: code.language.flatMap { $0.isEmpty ? nil : $0 }, text: Self.trimmingFinalNewline(code.code))
      case let html as HTMLBlock:
        // Shown as the text it is, never interpreted.
        return .code(language: "html", text: Self.trimmingFinalNewline(html.rawHTML))
      case let quote as BlockQuote:
        return .quote(blocks(quote.children, depth: depth + 1))
      case let list as UnorderedList:
        return .list(
          MarkdownList(ordered: false, start: 1, items: list.listItems.map { item($0, depth: depth) }))
      case let list as OrderedList:
        return .list(
          MarkdownList(
            ordered: true, start: Int(list.startIndex), items: list.listItems.map { item($0, depth: depth) }))
      case is ThematicBreak:
        return .rule
      case let table as Table:
        let head = Array(table.head.cells.map { inlines($0.children) })
        let rows = table.body.rows.map { Array($0.cells.map { inlines($0.children) }) }
        return .table(MarkdownTable(header: head, rows: Array(rows)))
      default:
        let text = markup.format().trimmingCharacters(in: .newlines)
        return text.isEmpty ? nil : .paragraph(AttributedString(text))
      }
    }

    func item(_ item: ListItem, depth: Int) -> MarkdownListItem {
      let checkbox: Bool? =
        switch item.checkbox {
        case .checked: true
        case .unchecked: false
        case nil: nil
        }
      return MarkdownListItem(checked: checkbox, blocks: blocks(item.children, depth: depth + 1))
    }

    func inlines(_ children: some Sequence<Markup>) -> AttributedString {
      var result = AttributedString()
      for child in children { append(child, to: &result, intent: []) }
      return result
    }

    /// Appends one inline node. Inline nesting is bounded by `isSafeToParse`.
    func append(_ markup: Markup, to result: inout AttributedString, intent: InlinePresentationIntent) {
      switch markup {
      case let text as Markdown.Text:
        result += styled(text.string, intent)
      case is SoftBreak:
        // A single newline breaks the line, as in GitHub comments, which is what people and agents expect.
        result += styled("\n", intent)
      case is LineBreak:
        result += styled("\n", intent)
      case let code as InlineCode:
        result += styled(code.code, intent.union(.code))
      case let emphasis as Emphasis:
        for child in emphasis.children { append(child, to: &result, intent: intent.union(.emphasized)) }
      case let strong as Strong:
        for child in strong.children { append(child, to: &result, intent: intent.union(.stronglyEmphasized)) }
      case let strike as Strikethrough:
        for child in strike.children { append(child, to: &result, intent: intent.union(.strikethrough)) }
      case let link as Link:
        appendLink(link, to: &result, intent: intent)
      case let image as Image:
        // Never loaded. The description and the address are shown as text.
        let description = image.plainText.isEmpty ? "image" : image.plainText
        result += styled("[\(description)]", intent)
        if let source = image.source, !source.isEmpty {
          result += MarkdownContent.address(source)
        }
      case let html as InlineHTML:
        result += styled(html.rawHTML, intent.union(.code))
      default:
        result += styled(markup.format(), intent)
      }
    }

    func appendLink(_ link: Link, to result: inout AttributedString, intent: InlinePresentationIntent) {
      var text = AttributedString()
      for child in link.children { append(child, to: &text, intent: intent) }
      let destination = link.destination ?? ""
      let url = MarkdownContent.openableURL(destination)
      if let url {
        text.link = url
        text.underlineStyle = .single
      }
      result += text
      // The address is shown unless the text already is the address.
      let shown = String(text.characters)
      if !destination.isEmpty, shown != destination, shown != url?.absoluteString {
        result += MarkdownContent.address(destination)
      }
    }

    func styled(_ string: String, _ intent: InlinePresentationIntent) -> AttributedString {
      var text = AttributedString(string)
      if !intent.isEmpty { text.inlinePresentationIntent = intent }
      return text
    }

    static func trimmingFinalNewline(_ text: String) -> String {
      text.hasSuffix("\n") ? String(text.dropLast()) : text
    }
  }

  /// A link's address, shown after its text in a secondary style.
  static func address(_ destination: String) -> AttributedString {
    var text = AttributedString(" (\(visible(destination)))")
    text.markdownRole = .address
    return text
  }

  /// Text with its invisible direction controls written out, such as `\u{202E}`, so an address reads in
  /// the order its characters are in.
  static func visible(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069:
        result += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
      default:
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  /// The URL a click may open: only `http` and `https`, with a host.
  public static func openableURL(_ destination: String) -> URL? {
    guard let url = URL(string: destination), let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https", url.host?.isEmpty == false
    else { return nil }
    return url
  }
}

/// One block of a comment.
nonisolated public indirect enum MarkdownBlock: Hashable, Sendable {
  case paragraph(AttributedString)
  case heading(level: Int, AttributedString)
  /// Code, or HTML shown as its source.
  case code(language: String?, text: String)
  case quote([MarkdownBlock])
  case list(MarkdownList)
  case table(MarkdownTable)
  case rule

  public var plainText: String {
    switch self {
    case let .paragraph(text), let .heading(_, text): String(text.characters)
    case let .code(_, text): text
    case let .quote(blocks): blocks.map(\.plainText).joined(separator: "\n")
    case let .list(list):
      list.items.map { item in item.blocks.map(\.plainText).joined(separator: "\n") }.joined(separator: "\n")
    case let .table(table):
      ([table.header] + table.rows).map { $0.map { String($0.characters) }.joined(separator: " | ") }
        .joined(separator: "\n")
    case .rule: "---"
    }
  }

  /// The first line with text, keeping inline styles. Nil when the block has none.
  var firstLine: AttributedString? {
    switch self {
    case let .paragraph(text), let .heading(_, text): Self.firstLine(of: text)
    case let .code(_, text):
      Self.firstLine(of: AttributedString(text)).map { line in
        var line = line
        line.inlinePresentationIntent = .code
        return line
      }
    case let .quote(blocks): blocks.lazy.compactMap(\.firstLine).first
    case let .list(list): list.items.lazy.flatMap(\.blocks).compactMap(\.firstLine).first
    case .table, .rule: Self.firstLine(of: AttributedString(plainText))
    }
  }

  /// The first line of `text` that is not empty.
  static func firstLine(of text: AttributedString) -> AttributedString? {
    var start = text.startIndex
    while start < text.endIndex {
      let end = text.characters[start...].firstIndex(of: "\n") ?? text.endIndex
      if start < end { return AttributedString(text[start..<end]) }
      guard end < text.endIndex else { break }
      start = text.characters.index(after: end)
    }
    return nil
  }
}

nonisolated public struct MarkdownList: Hashable, Sendable {
  public var ordered: Bool
  public var start: Int
  public var items: [MarkdownListItem]
}

nonisolated public struct MarkdownListItem: Hashable, Sendable {
  /// A task list item's box: nil when the item has none.
  public var checked: Bool?
  public var blocks: [MarkdownBlock]
}

nonisolated public struct MarkdownTable: Hashable, Sendable {
  public var header: [AttributedString]
  public var rows: [[AttributedString]]
}

// MARK: - Attributes

/// What a run of text is, beyond its inline presentation, so the view can style it.
nonisolated public enum MarkdownRole: Hashable, Sendable, Codable {
  /// A link's address, shown after its text.
  case address
}

nonisolated public enum MarkdownRoleAttribute: AttributedStringKey {
  public typealias Value = MarkdownRole
  public static let name = "dev.diffraction.markdownRole"
}

nonisolated extension AttributeScopes {
  nonisolated public struct ReviewUIAttributes: AttributeScope {
    public let markdownRole: MarkdownRoleAttribute
    public let foundation: FoundationAttributes
  }

  public var reviewUI: ReviewUIAttributes.Type { ReviewUIAttributes.self }
}

nonisolated extension AttributeDynamicLookup {
  public subscript<T: AttributedStringKey>(dynamicMember keyPath: KeyPath<AttributeScopes.ReviewUIAttributes, T>) -> T {
    self[T.self]
  }
}

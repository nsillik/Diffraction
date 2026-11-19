import SwiftUI

/// Draws a comment's Markdown: paragraphs, headings, emphasis, inline code, code blocks, lists, quotes,
/// tables, and links. See ``MarkdownContent`` for what untrusted text cannot do.
///
/// Text is parsed once, off the main actor, and kept in ``MarkdownCache``. Until it is parsed, it shows as
/// plain text.
public struct MarkdownView: View {
  let text: String
  @State private var parsed: (text: String, content: MarkdownContent)?

  public init(_ text: String) {
    self.text = text
  }

  private var content: MarkdownContent? {
    if let parsed, parsed.text == text { return parsed.content }
    return MarkdownCache.shared.content(for: text)
  }

  public var body: some View {
    Group {
      if let content {
        MarkdownBlocks(blocks: content.blocks)
      } else {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
      }
    }
    // Only http and https links open, in the default browser. Anything else does nothing.
    .environment(
      \.openURL,
      OpenURLAction { url in
        MarkdownContent.openableURL(url.absoluteString) != nil ? .systemAction : .discarded
      }
    )
    .accessibilityElement(children: .combine)
    .task(id: text) {
      guard content == nil else { return }
      let text = text
      let parsed = await MarkdownCache.shared.parse(text)
      self.parsed = (text, parsed)
    }
  }
}

/// Parsed messages by their text, so a thread re-drawn while the reader types parses nothing again.
///
/// It keeps at most ``limit`` messages, least recently used out.
@MainActor
public final class MarkdownCache {
  public static let shared = MarkdownCache()
  static let limit = 512
  private var entries: [String: MarkdownContent] = [:]
  private var order: [String] = []
  private var parsing: [String: Task<MarkdownContent, Never>] = [:]

  public func content(for text: String) -> MarkdownContent? {
    entries[text]
  }

  /// Parses text off the main actor, once however many views ask at the same time.
  public func parse(_ text: String) async -> MarkdownContent {
    if let known = entries[text] { return known }
    let task = parsing[text] ?? Task { await MarkdownContent.parse(text) }
    parsing[text] = task
    let content = await task.value
    parsing[text] = nil
    store(content, for: text)
    return content
  }

  private func store(_ content: MarkdownContent, for text: String) {
    if entries[text] == nil { order.append(text) }
    entries[text] = content
    while order.count > Self.limit {
      entries[order.removeFirst()] = nil
    }
  }

  var count: Int { entries.count }
}

struct MarkdownBlocks: View {
  let blocks: [MarkdownBlock]

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
        MarkdownBlockView(block: block)
      }
    }
  }
}

struct MarkdownBlockView: View {
  let block: MarkdownBlock

  var body: some View {
    switch block {
    case let .paragraph(text):
      InlineCodeText(display(text))
        .fixedSize(horizontal: false, vertical: true)
    case let .heading(level, text):
      InlineCodeText(display(text))
        .commentFont(size: level <= 1 ? 15 : level == 2 ? 13 : 11, weight: .bold)
        .fixedSize(horizontal: false, vertical: true)
    case let .code(_, text):
      ScrollView(.horizontal) {
        Text(verbatim: text)
          .commentFont(size: 12, design: .monospaced)
          .fixedSize()
          .padding(8)
      }
      .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary.opacity(0.6)))
      .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    case let .quote(blocks):
      HStack(alignment: .top, spacing: 8) {
        RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3)
        MarkdownBlocks(blocks: blocks).foregroundStyle(.secondary)
      }
      .fixedSize(horizontal: false, vertical: true)
    case let .list(list):
      VStack(alignment: .leading, spacing: 4) {
        ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            marker(list: list, index: index, item: item)
            MarkdownBlocks(blocks: item.blocks)
          }
        }
      }
    case let .table(table):
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
        GridRow {
          ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in InlineCodeText(display(cell)).bold() }
        }
        Divider()
        ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
          GridRow {
            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in InlineCodeText(display(cell)) }
          }
        }
      }
    case .rule:
      Divider()
    }
  }

  @ViewBuilder
  private func marker(list: MarkdownList, index: Int, item: MarkdownListItem) -> some View {
    if let checked = item.checked {
      Image(systemName: checked ? "checkmark.square" : "square")
        .foregroundStyle(.secondary)
        .accessibilityLabel(checked ? "Done" : "Not done")
    } else if list.ordered {
      Text("\(list.start + index).").monospacedDigit().foregroundStyle(.secondary)
    } else {
      Text("\u{2022}").foregroundStyle(.secondary)
    }
  }

  /// Gives link addresses a secondary colour. Other styles come from inline presentation intents.
  private func display(_ text: AttributedString) -> AttributedString {
    var text = text
    for run in text.runs where run.markdownRole == .address {
      text[run.range].foregroundColor = .secondary
    }
    return text
  }
}

/// Text whose inline code is drawn as on GitHub: monospaced, on a tinted, rounded background a little wider
/// than the code (issue #45).
///
/// SwiftUI draws the `.code` intent only as a monospaced font. A `TextRenderer` draws the background behind
/// each code run, so the text stays one `Text`: it wraps, a run that wraps gets a background on each line,
/// and selecting and copying give exactly the characters. The padding is extra kerning, after the character
/// before the code and after the code's last character, so the background never covers the spaces beside it.
public struct InlineCodeText: View {
  let text: AttributedString
  @Environment(\.commentTextScale) private var scale

  public init(_ text: AttributedString) {
    self.text = text
  }

  public var body: some View {
    if Self.drawsTint(text) {
      let padding = Self.padding(scale: scale)
      Self.text(text, padding: padding).textRenderer(InlineCodeRenderer(padding: padding))
    } else {
      // No code, or more than any real comment has: the code is still monospaced, without the tint.
      Text(text)
    }
  }

  /// Text with more code runs than this draws them without the tint. Comment text is untrusted, and each run
  /// is a `Text` of its own, so the count is bounded as the parser's nesting is (see docs/agentic-features.md,
  /// "Markdown").
  static let maximumTintedRuns = 200

  /// Whether the text has code to tint, and few enough runs of it.
  static func drawsTint(_ text: AttributedString) -> Bool {
    var count = 0
    for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
      count += 1
      if count > maximumTintedRuns { return false }
    }
    return count > 0
  }

  /// The space beside inline code, 3 points at the standard size, scaled with the comment text.
  static func padding(scale: CGFloat) -> CGFloat {
    (3 * scale).rounded()
  }

  static func hasCode(_ text: AttributedString) -> Bool {
    text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true }
  }

  /// The text, with each code run tagged for the renderer and `padding` of space before and after it.
  static func text(_ text: AttributedString, padding: CGFloat) -> Text {
    let segments = segments(text)
    let parts = segments.enumerated().map { index, segment -> Text in
      var piece = segment.text
      let nextIsCode = index + 1 < segments.count && segments[index + 1].isCode
      if segment.isCode || nextIsCode, let last = piece.characters.indices.last {
        piece[last...].kern = padding
      }
      let part = Text(piece)
      return segment.isCode ? part.customAttribute(InlineCodeRun()) : part
    }
    return joined(parts[...])
  }

  /// Joins texts in halves, so the result nests only about log₂ n deep. SwiftUI resolves nested texts
  /// recursively, on the main thread.
  static func joined(_ parts: ArraySlice<Text>) -> Text {
    switch parts.count {
    case 0: return Text(verbatim: "")
    case 1: return parts[parts.startIndex]
    default:
      let middle = parts.startIndex + parts.count / 2
      return Text("\(joined(parts[..<middle]))\(joined(parts[middle...]))")
    }
  }

  /// How deep ``joined(_:)`` nests `count` parts.
  static func depth(joining count: Int) -> Int {
    count <= 1 ? 0 : 1 + depth(joining: count - count / 2)
  }

  /// The text split where it goes in or out of code, in order.
  static func segments(_ text: AttributedString) -> [(text: AttributedString, isCode: Bool)] {
    var segments: [(text: AttributedString, isCode: Bool)] = []
    for run in text.runs {
      let isCode = run.inlinePresentationIntent?.contains(.code) == true
      let piece = AttributedString(text[run.range])
      if let last = segments.last, last.isCode == isCode {
        segments[segments.count - 1].text += piece
      } else {
        segments.append((piece, isCode))
      }
    }
    return segments
  }
}

/// Marks a run of inline code for ``InlineCodeRenderer``.
struct InlineCodeRun: TextAttribute {}

/// Draws a tinted, rounded background behind each run of inline code, then the text.
struct InlineCodeRenderer: TextRenderer {
  /// The space ``InlineCodeText`` leaves before the code, and after it inside the run.
  var padding: CGFloat

  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    for line in layout {
      let lineStart = line.typographicBounds.rect.minX
      for run in line where run[InlineCodeRun.self] != nil {
        let rect = run.typographicBounds.rect
        // Code that starts a line has no space before it, so its tint starts at the text's edge.
        let leading = rect.minX - padding < lineStart ? 0 : padding
        context.fill(Self.background(for: rect, padding: leading), with: .color(Self.fill))
      }
      for run in line { context.draw(run) }
    }
  }

  /// The background behind a code run: out into the space left before it, and to the run's end, which
  /// includes the space after its last character.
  static func background(for rect: CGRect, padding: CGFloat) -> Path {
    let box = CGRect(x: rect.minX - padding, y: rect.minY, width: rect.width + padding, height: rect.height)
    return Path(roundedRect: box, cornerRadius: (rect.height * 0.22).rounded())
  }

  /// A faint tint of the text colour, so it reads in light and dark and on a selected row.
  static let fill = Color(nsColor: .quaternaryLabelColor)
}

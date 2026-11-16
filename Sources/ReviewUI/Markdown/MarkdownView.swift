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
      Text(display(text))
        .fixedSize(horizontal: false, vertical: true)
    case let .heading(level, text):
      Text(display(text))
        .font(level <= 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
        .fixedSize(horizontal: false, vertical: true)
    case let .code(_, text):
      ScrollView(.horizontal) {
        Text(verbatim: text)
          .font(.system(.callout, design: .monospaced))
          .fixedSize()
          .padding(8)
      }
      .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary.opacity(0.6)))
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
          ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in Text(display(cell)).bold() }
        }
        Divider()
        ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
          GridRow {
            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(display(cell)) }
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

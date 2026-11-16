import SwiftUI

/// Draws a comment's Markdown: paragraphs, headings, emphasis, inline code, code blocks, lists, quotes,
/// tables, and links. See ``MarkdownContent`` for what untrusted text cannot do.
public struct MarkdownView: View {
  let content: MarkdownContent

  public init(_ content: MarkdownContent) {
    self.content = content
  }

  public init(_ text: String) {
    self.content = MarkdownContent(parsing: text)
  }

  public var body: some View {
    MarkdownBlocks(blocks: content.blocks)
      // Only http and https links open, in the default browser. Anything else does nothing.
      .environment(
        \.openURL,
        OpenURLAction { url in
          MarkdownContent.openableURL(url.absoluteString) != nil ? .systemAction : .discarded
        })
      .accessibilityElement(children: .combine)
  }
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

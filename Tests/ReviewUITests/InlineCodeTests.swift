import AppKit
import Foundation
import SwiftUI
import Testing

@testable import ReviewUI

/// Inline code in comments is drawn on a tinted, rounded background, as on GitHub (issue #45).
@MainActor
@Suite struct InlineCodeTests {
  func paragraph(_ markdown: String) throws -> AttributedString {
    let content = MarkdownContent(parsing: markdown)
    guard case let .paragraph(text) = try #require(content.blocks.first) else {
      Issue.record("Expected a paragraph in \(content.blocks)")
      return AttributedString()
    }
    return text
  }

  @Test func codeRunsAreSplitOutAndTheRestStaysTogether() throws {
    let text = try paragraph("Move **below** the `## Components` heading, and `a` `b`.")

    let segments = InlineCodeText.segments(text)

    #expect(segments.map { String($0.text.characters) } == ["Move below the ", "## Components", " heading, and ", "a", " ", "b", "."])
    #expect(segments.map(\.isCode) == [false, true, false, true, false, true, false])
    // Styles inside a segment are kept: the bold run is still bold.
    let bold = segments[0].text.runs.first { $0.inlinePresentationIntent == .stronglyEmphasized }
    #expect(bold.map { String(segments[0].text[$0.range].characters) } == "below")
    #expect(InlineCodeText.hasCode(text))
    #expect(!InlineCodeText.hasCode(try paragraph("No code here.")))
  }

  @Test func theBackgroundReachesIntoTheSpaceLeftBesideTheCode() {
    let box = InlineCodeRenderer.background(for: CGRect(x: 10, y: 0, width: 60, height: 16), padding: 3).boundingRect
    #expect(box.minX == 7 && box.maxX == 70 && box.height == 16)
    // The space follows the comment text size.
    #expect(InlineCodeText.padding(scale: 1) == 3)
    #expect(InlineCodeText.padding(scale: 1.5) > InlineCodeText.padding(scale: 1))
  }

  /// The space is kerning, so the characters, and so what is selected and copied, are unchanged.
  @Test func theSpaceBesideTheCodeAddsNoCharacters() throws {
    let text = try paragraph("Move below the `## Components` heading.")
    let segments = InlineCodeText.segments(text)
    #expect(segments.map { String($0.text.characters) }.joined() == String(text.characters))
  }

  /// The tint is drawn, and text without code is drawn exactly as a plain `Text`.
  @Test func theTintIsDrawnOnlyWhereThereIsCode() throws {
    let code = try paragraph("Move below the `## Components` heading.")
    let plain = try paragraph("Move below the Components heading.")

    #expect(render(InlineCodeText(code)) != render(Text(code)))
    #expect(render(InlineCodeText(plain)) == render(Text(plain)))
  }

  @Test func theInspectorsFirstLineKeepsItsCode() {
    let content = MarkdownContent(parsing: "\n\nRename `total` to `sum`.\nSecond line.")
    let line = content.firstLine
    #expect(String(line.characters) == "Rename total to sum.")
    #expect(InlineCodeText.segments(line).filter(\.isCode).map { String($0.text.characters) } == ["total", "sum"])

    let listed = MarkdownContent(parsing: "- `first` item\n- second")
    #expect(String(listed.firstLine.characters) == "first item")
    let fenced = MarkdownContent(parsing: "```\n\nlet a = 1\nlet b = 2\n```")
    #expect(String(fenced.firstLine.characters) == "let a = 1")
    #expect(InlineCodeText.hasCode(fenced.firstLine))
    #expect(MarkdownContent(parsing: "").firstLine == AttributedString())
  }

  /// Comment text is untrusted. The most code spans the parser's limits let through, 64,000 in 256 KB, are laid
  /// out on the main thread without a tint, and without nesting a `Text` per span.
  @Test func theMostCodeSpansTheLimitsAllowAreLaidOutOnTheMainThread() async throws {
    let body = String(repeating: "`a` ", count: 64_000)
    #expect(MarkdownContent.isSafeToParse(body))
    let content = await MarkdownContent.parse(body)
    guard case let .paragraph(text) = try #require(content.blocks.first) else {
      Issue.record("Expected a paragraph")
      return
    }
    #expect(InlineCodeText.segments(text).filter(\.isCode).count == 64_000)
    #expect(!InlineCodeText.drawsTint(text))

    let hosting = NSHostingView(rootView: InlineCodeText(text).frame(width: 600))
    hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    hosting.layoutSubtreeIfNeeded()
    #expect(hosting.fittingSize.height > 400)
  }

  /// Up to the cap the tint is drawn, and the texts are joined in halves, nine deep at most.
  @Test func textsAtTheCapAreTintedAndJoinedShallowly() throws {
    let atCap = try paragraph(String(repeating: "`a` ", count: InlineCodeText.maximumTintedRuns))
    let overCap = try paragraph(String(repeating: "`a` ", count: InlineCodeText.maximumTintedRuns + 1))
    #expect(InlineCodeText.drawsTint(atCap))
    #expect(!InlineCodeText.drawsTint(overCap))

    let segments = InlineCodeText.segments(atCap).count
    #expect(InlineCodeText.depth(joining: segments) <= 9)
    #expect(InlineCodeText.depth(joining: 1) == 0 && InlineCodeText.depth(joining: 2) == 1)

    let hosting = NSHostingView(rootView: InlineCodeText(atCap).frame(width: 600))
    hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    hosting.layoutSubtreeIfNeeded()
    #expect(hosting.fittingSize.height > 0)
  }

  /// A click on an inspector row selects the thread, so a link in its preview is text.
  @Test func theInspectorsPreviewHasNoLiveLinks() {
    let content = MarkdownContent(parsing: "See [the docs](https://example.com) and `code`.")
    #expect(content.firstLine.runs.contains { $0.link != nil })
    let preview = InspectorRow.preview(content)
    #expect(!preview.runs.contains { $0.link != nil })
    #expect(InlineCodeText.hasCode(preview))
    #expect(String(preview.characters) == String(content.firstLine.characters))
  }

  /// The pixels of a view drawn at a fixed size, light.
  func render(_ view: some View) -> Data? {
    let hosting = NSHostingView(rootView: view.font(.system(size: 13)).frame(width: 360, height: 40, alignment: .topLeading))
    hosting.appearance = NSAppearance(named: .aqua)
    hosting.frame = NSRect(x: 0, y: 0, width: 360, height: 40)
    hosting.layoutSubtreeIfNeeded()
    guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    return bitmap.tiffRepresentation
  }
}

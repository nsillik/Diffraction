import AppKit
import Git
import Highlighting
import Testing

@testable import DiffViewer

@MainActor
@Suite struct TypesetLineTests {
  let metrics = DiffMetrics()
  var attributes: TextAttributes {
    TextAttributes(metrics: metrics, theme: ResolvedTheme(appearance: NSAppearance(named: .aqua)!, increaseContrast: false, generation: 0))
  }

  @Test func aShortLineIsOneSegment() {
    let line = TypesetLine(text: "let total = 0", runs: [], attributes: attributes)
    #expect(line.segments.count == 1)
    #expect(line.length == 13)
    #expect(abs(line.width - 13 * metrics.advance) < 0.5)
  }

  @Test func aLongLineIsChunkedAndPlacedByItsLength() {
    let text = String(repeating: "abcdefghij", count: 300)
    let line = TypesetLine(text: text as NSString, runs: [], attributes: attributes)
    #expect(line.segments.count == 12)
    #expect(line.segments.map(\.range.count).reduce(0, +) == 3_000)
    #expect(line.segments[5].x == CGFloat(5 * TypesetLine.chunkLength) * metrics.advance)
    #expect(line.width == 3_000 * metrics.advance)
  }

  @Test func chunksNeverSplitASurrogatePair() {
    // An emoji is two UTF-16 units. Put one across the first chunk boundary.
    let text = String(repeating: "a", count: TypesetLine.chunkLength - 1) + "😀" + String(repeating: "b", count: 1_100)
    let line = TypesetLine(text: text as NSString, runs: [], attributes: attributes)
    #expect(line.segments[0].range == 0..<(TypesetLine.chunkLength - 1))
    #expect(line.segments[1].range.lowerBound == TypesetLine.chunkLength - 1)
    // That chunk is not plain ASCII, so it was measured rather than assumed.
    #expect(line.segments[1].width != CGFloat(line.segments[1].range.count) * metrics.advance)
  }

  @Test func offsetsAndPositionsRoundTripInLongLines() {
    let line = TypesetLine(text: String(repeating: "0123456789", count: 200) as NSString, runs: [], attributes: attributes)
    for offset in [0, 1, 255, 256, 257, 1_000, 1_999] {
      let x = line.x(at: offset)
      #expect(abs(x - CGFloat(offset) * metrics.advance) < 0.5)
      #expect(line.offset(atX: x + metrics.advance * 0.2) == offset)
    }
    #expect(line.offset(atX: -10) == 0)
    #expect(line.offset(atX: line.width + 10) == 2_000)
  }

  @Test func runsAreClippedToAChunk() {
    let runs: ArraySlice<StyleRun> = [
      StyleRun(start: 0, length: 10, style: .keyword), StyleRun(start: 250, length: 20, style: .string),
      StyleRun(start: 600, length: 5, style: .number),
    ][...]
    #expect(runs.clipped(to: 256..<512).map(\.start) == [250])
    #expect(runs.clipped(to: 0..<256).map(\.start) == [0, 250])
    #expect(runs.clipped(to: 700..<800).isEmpty)
  }

  @Test func theCacheIsBoundedByTotalLength() {
    let cache = TypesetCache(limit: 100, unitLimit: 5_000)
    let blob = ObjectID(String(repeating: "a", count: 40))
    let long = String(repeating: "x", count: 2_000) as NSString
    for line in 1...2 {
      _ = cache.line(.init(blob: blob, line: line, highlighted: false)) {
        TypesetLine(text: long, runs: [], attributes: attributes)
      }
    }
    #expect(cache.size == (2, 4_000))

    // A third line would pass 5,000 units, so the cache starts again with only that line.
    _ = cache.line(.init(blob: blob, line: 3, highlighted: false)) { TypesetLine(text: long, runs: [], attributes: attributes) }
    #expect(cache.size == (1, 2_000))
  }

  /// Visual lines take far more memory than the text, so a wrapped line scrolled through does not keep them all.
  @Test func theCacheDropsVisualLinesPastTheirLimitAndKeepsTheText() {
    let cache = TypesetCache(limit: 100, unitLimit: 100_000, visualUnitLimit: 1_000)
    let key = TypesetCache.Key(blob: ObjectID(String(repeating: "a", count: 40)), line: 1, highlighted: false)
    let text = String(repeating: "x", count: 2_000)
    let wrap = LineWrapper.wrap(Array(text.utf8)[...], columns: 100)
    #expect(wrap.lineCount == 20)
    let make = { TypesetLine(text: text as NSString, runs: [], attributes: attributes) }

    let line = cache.line(key, make: make)
    for index in 0..<10 { _ = line.visualLine(index, wrap: wrap) }
    // Drawing a visual line again does not count it again.
    _ = line.visualLine(0, wrap: wrap)
    #expect(cache.typesetVisualUnits == 1_000)
    _ = line.visualLine(10, wrap: wrap)
    #expect(cache.typesetVisualUnits == 1_100)

    #expect(cache.line(key, make: make) === line)
    #expect(cache.typesetVisualUnits == 0)
    #expect(cache.size == (1, 2_000))

    // Wrapping to another width replaces the visual lines rather than adding to them.
    _ = line.visualLine(0, wrap: wrap)
    _ = line.visualLine(0, wrap: LineWrapper.wrap(Array(text.utf8)[...], columns: 50))
    #expect(cache.typesetVisualUnits == 50)
  }

  /// With wrapping on, a line that fits its column is not typeset a second time as a visual line.
  @Test func aLineThatFitsIsTypesetOnce() {
    let cache = TypesetCache()
    let text = "let total = 0"
    let key = TypesetCache.Key(blob: ObjectID(String(repeating: "a", count: 40)), line: 1, highlighted: false)
    let line = cache.line(key) { TypesetLine(text: text as NSString, runs: [], attributes: attributes) }

    let visual = line.visualLine(0, wrap: LineWrapper.wrap(Array(text.utf8)[...], columns: 80))

    #expect(visual.line === line.line(line.segments[0]))
    #expect(visual.range == 0..<text.utf16.count)
    #expect(cache.typesetVisualUnits == 0)
  }

  @Test func longLinesStyleChunksOnlyWhenDrawn() {
    let line = TypesetLine(text: String(repeating: "abcdefghij", count: 300) as NSString, runs: [], attributes: attributes)
    // Plain ASCII chunks are placed without typesetting; asking for one typesets it.
    let segment = line.segments[3]
    #expect(abs(CGFloat(CTLineGetTypographicBounds(line.line(segment), nil, nil, nil)) - segment.width) < 0.5)
  }
}

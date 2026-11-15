import AppKit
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
}

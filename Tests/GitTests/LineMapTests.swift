import Foundation
import Testing

@testable import Git

@Suite struct LineMapTests {
  func content(_ lines: [String]) -> FileContent {
    let bytes = Array(lines.map { $0 + "\n" }.joined().utf8)
    return FileContent(id: GitHash.blobID(bytes), utf8: bytes)
  }

  @Test func identityForEqualContent() {
    let a = content(["a", "b"])
    let map = LineMap(from: a, to: a)
    #expect(map.isIdentity)
    #expect(map.destination(of: 2) == .exact(2))
  }

  @Test func insertionsShiftLaterLines() {
    let map = LineMap(from: content(["a", "b", "c"]), to: content(["new", "a", "b", "inserted", "c"]))
    #expect(map.destination(of: 1) == .exact(2))
    #expect(map.destination(of: 2) == .exact(3))
    #expect(map.destination(of: 3) == .exact(5))
    #expect(map.source(of: 1) == nil)
    #expect(map.source(of: 4) == nil)
    #expect(map.source(of: 5) == 3)
  }

  @Test func deletionsAndReplacements() {
    let map = LineMap(
      from: content(["keep 1", "gone", "keep 2", "old x", "old y", "keep 3"]),
      to: content(["keep 1", "keep 2", "new x", "keep 3"]))
    #expect(map.destination(of: 2) == .deleted(after: 1))
    #expect(map.destination(of: 4) == .replaced(guess: 3, in: 3...3))
    #expect(map.destination(of: 5) == .replaced(guess: 3, in: 3...3))
    #expect(map.destination(of: 6) == .exact(4))
  }

  @Test func whitespaceChangesAreKept() {
    let map = LineMap(from: content(["func f() {", "  return 1", "}"]), to: content(["func f() {", "    return 1", "}"]))
    #expect(map.destination(of: 2) == .whitespace(2))
  }

  /// Deleting one of two braces that differ only in indentation keeps the byte-identical one.
  @Test func slidesToTheExactNeighbour() {
    let map = LineMap(from: content(["a {", "  b {", "  }", "}", "c"]), to: content(["a {", "  b {", "}", "c"]))
    #expect(map.destination(of: 4) == .exact(3))
    #expect(map.destination(of: 3).line == nil)
  }

  @Test func repeatedLinesDoNotPullTheAlignment() {
    let before = ["struct A {", "}", "", "struct B {", "  var x: Int", "}", ""]
    let after = ["struct A {", "}", "", "struct New {", "}", "", "struct B {", "  var x: Int", "}", ""]
    let map = LineMap(from: content(before), to: content(after))
    #expect(map.destination(of: 4) == .exact(7))
    #expect(map.destination(of: 6) == .exact(9))
  }

  @Test(.timeLimit(.minutes(1))) func mapsAHundredThousandLinesQuickly() {
    let before = (0..<100_000).map { "line \($0) of a long generated file" }
    var after = before
    for index in stride(from: 99_000, through: 0, by: -2_000) { after.insert("inserted \(index)", at: index) }
    let start = ContinuousClock.now
    let map = LineMap(from: content(before), to: content(after))
    print("LINEMAP 100,000 lines, 50 insertions: \(start.duration(to: .now))")
    #expect(start.duration(to: .now) < .seconds(20))
    #expect(map.destination(of: 100_000) == .exact(100_050))
  }

  @Test(.timeLimit(.minutes(1))) func identicalLinesStayFast() {
    let before = Array(repeating: "}", count: 100_000)
    var after = before
    after.insert(contentsOf: ["{", "x", "{"], at: 50_000)
    let start = ContinuousClock.now
    let map = LineMap(from: content(before), to: content(after))
    print("LINEMAP 100,000 identical lines: \(start.duration(to: .now))")
    #expect(start.duration(to: .now) < .seconds(20))
    #expect(map.destination(of: 1) == .exact(1))
    #expect(map.destination(of: 100_000) == .exact(100_003))
  }

  /// A gap past the edit-distance cap gives up rather than growing the trace: about D² integers, 8 MB at
  /// the cap of 1,000.
  @Test(.timeLimit(.minutes(1))) func gapsPastTheCapAreReplaced() {
    let before = Array(repeating: "a", count: 5_000)
    let after = Array(repeating: "b", count: 5_000)
    let start = ContinuousClock.now
    let map = LineMap(from: content(before), to: content(after))
    print("LINEMAP gap past the cap: \(start.duration(to: .now))")
    #expect(start.duration(to: .now) < .seconds(20))
    #expect(map.destination(of: 1).line == nil)
    #expect(LineDiff.maximumEditDistance == 1_000)
  }

  @Test func crlfIsNotExact() {
    let map = LineMap(from: content(["a", "b"]), to: content(["a\r", "b"]))
    #expect(map.destination(of: 1) == .whitespace(1))
    #expect(map.destination(of: 2) == .exact(2))
  }
}

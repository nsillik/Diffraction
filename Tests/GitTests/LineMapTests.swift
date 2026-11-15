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
}

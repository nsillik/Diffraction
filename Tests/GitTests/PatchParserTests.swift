import Foundation
import Testing

@testable import Git

@Suite struct PatchParserTests {
  @Test func splitsUnquotedHeaderPaths() {
    let (old, new) = PatchParser.headerPaths(ArraySlice("a/dir/with b/space b/dir/with b/space".utf8))!
    #expect(old == "dir/with b/space")
    #expect(new == "dir/with b/space")
  }

  @Test func unquotesPaths() {
    #expect(PatchParser.unquote(ArraySlice(#""a/caf\303\251 \"x\"\tz""#.utf8)) == Array("a/café \"x\"\tz".utf8))
    let (old, new) = PatchParser.headerPaths(ArraySlice(#""a/sp ace\303\251" "b/sp ace\303\251""#.utf8))!
    #expect(old == "sp aceé")
    #expect(new == "sp aceé")
  }

  @Test func parsesHunkHeaders() {
    let hunk = PatchParser.parseHunkHeader(ArraySlice("@@ -1 +0,0 @@ func f() {".utf8))
    #expect(hunk?.oldStart == 1)
    #expect(hunk?.oldCount == 1)
    #expect(hunk?.newStart == 0)
    #expect(hunk?.newCount == 0)
    #expect(hunk?.heading == "func f() {")
    #expect(PatchParser.parseHunkHeader(ArraySlice("@@ -x +1 @@".utf8)) == nil)
  }

  @Test func rejectsTruncatedHunks() {
    let patch = "diff --git a/f b/f\nindex 1111111..2222222 100644\n--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n a\n"
    #expect(throws: GitError.self) { try PatchParser.parse(Array(patch.utf8)) }
  }

  @Test func rebuildsWithMissingNewlines() throws {
    let base = Array("a\nb".utf8)
    let hunks = Array("@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n\\ No newline at end of file\n".utf8)
    #expect(try Rebuild.newSide(base: base, hunks: hunks) == Array("a\nc".utf8))

    let gains = Array("@@ -2 +2 @@\n-b\n\\ No newline at end of file\n+b\n".utf8)
    #expect(try Rebuild.newSide(base: base, hunks: gains) == Array("a\nb\n".utf8))

    let keepsTail = Array("@@ -1 +1 @@\n-a\n+A\n".utf8)
    #expect(try Rebuild.newSide(base: base, hunks: keepsTail) == Array("A\nb".utf8))
  }

  @Test func rejectsHunksOutsideTheBase() {
    #expect(throws: GitError.self) {
      try Rebuild.newSide(base: Array("a\n".utf8), hunks: Array("@@ -5 +5 @@\n-x\n+y\n".utf8))
    }
  }
}

import Foundation
import Testing

@testable import Git

@Suite struct FileContentTests {
  let id = ObjectID(String(repeating: "c", count: 40))

  func content(_ text: String) -> FileContent {
    FileContent(id: id, decoding: Array(text.utf8))
  }

  @Test func splitsLinesAsGitCountsThem() {
    #expect(content("").lineCount == 0)
    #expect(content("a").lineCount == 1)
    #expect(content("a\n").lineCount == 1)
    #expect(content("a\n\n").lineCount == 2)
    let text = content("one\ntwo\nthree")
    #expect(text.lineCount == 3)
    #expect(!text.endsWithNewline)
    #expect((1...3).map(text.line) == ["one", "two", "three"])
  }

  @Test func dropsCRLFEndings() {
    let text = content("one\r\ntwo\r\n")
    #expect(text.lineCount == 2)
    #expect(text.line(1) == "one")
    #expect(text.line(2) == "two")
  }

  @Test func decodesByteOrderMarkAndLatin1() {
    let marked = FileContent(id: id, decoding: [0xEF, 0xBB, 0xBF] + Array("é\n".utf8))
    #expect(marked.encoding == .utf8WithByteOrderMark)
    #expect(marked.line(1) == "é")

    let latin1 = FileContent(id: id, decoding: [0x63, 0x61, 0x66, 0xE9, 0x0A])
    #expect(latin1.encoding == .latin1)
    #expect(latin1.line(1) == "café")
  }
}

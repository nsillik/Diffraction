import Foundation
import Git
import Testing

@testable import Highlighting

@Suite struct HighlightCacheRetentionTests {
  func result(_ text: String, language: LanguageID?) -> HighlightResult {
    let bytes = Array(text.utf8)
    let content = FileContent(id: GitHash.blobID(bytes), utf8: bytes)
    return HighlightResult(
      key: HighlightKey(content: content.id, language: language), text: .plain(lineCount: content.lineCount),
      outcome: .highlighted)
  }

  @Test func dropsResultsForReleasedWorkingTreeVersions() {
    let retention = ContentRetention()
    let cache = HighlightCache(retention: retention)
    let committed = result("committed\n", language: LanguageID("swift"))
    let version = result("version\n", language: LanguageID("swift"))
    // The same blob under another name, highlighted as another language.
    let sameBlob = HighlightResult(
      key: HighlightKey(content: version.key.content, language: nil), text: version.text, outcome: .unsupportedLanguage)
    for entry in [committed, version, sameBlob] { cache.store(entry) }
    retention.markWorkingTree(version.key.content)
    let window = retention.makeHolder()
    retention.hold([committed.key.content, version.key.content], by: window)

    retention.hold([committed.key.content], by: window)

    #expect(cache.result(for: version.key) == nil)
    #expect(cache.result(for: sameBlob.key) == nil)
    #expect(cache.result(for: committed.key) != nil)
    #expect(cache.totalBytes == committed.text.memoryBytes)
  }
}

import Foundation
import Testing

@testable import Git

/// Object folders passed to git as alternates, including paths with colons (issue #27).
@Suite struct AlternatesTests {
  @Test func entriesWithColonsOrQuotesAreQuotedAsGitReadsThem() {
    #expect(Git.alternateEntry("/plain/objects") == "/plain/objects")
    #expect(Git.alternateEntry("/a:b/objects") == #""/a:b/objects""#)
    #expect(Git.alternateEntry(#""quoted/objects"#) == #""\"quoted/objects""#)
    #expect(Git.alternateEntry("/back\\slash:x") == #""/back\\slash:x""#)
  }

  @Test func anObjectInAFolderWithAColonIsRead() async throws {
    let repository = try await TestRepository()
    try repository.write("a.txt", "one\n")
    try await repository.commitAll()
    let located = try await repository.locate()
    let scratch = repository.root.appendingPathComponent("scratch:1/objects", isDirectory: true)
    let review = repository.root.appendingPathComponent("review:2/objects", isDirectory: true)
    for folder in [scratch, review] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    // An object only in the review's folder, written there by a git that sees nothing else.
    var writer = repository.git
    writer.additionalEnvironment["GIT_OBJECT_DIRECTORY"] = review.path
    let loose = repository.root.appendingPathComponent("loose.txt")
    try Data("only here\n".utf8).write(to: loose)
    let blob = String(decoding: try await writer.output(["hash-object", "-w", loose.path], in: repository.path), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let reader = repository.git.reading(located, from: [scratch.path, review.path])
    let text = String(decoding: try await reader.output(["cat-file", "-p", blob], in: repository.path), as: UTF8.self)
    #expect(text == "only here\n")
    // The repository's own objects are still the last alternate.
    let committed = try await reader.output(["cat-file", "-p", "HEAD:a.txt"], in: repository.path)
    #expect(String(decoding: committed, as: UTF8.self) == "one\n")
  }
}

// Checks that the vendored sources fit together: every grammar loads into the vendored core,
// every assembled query compiles against its grammar, and the local patches hold.
// The query files ship with the Highlighting module, and the highlighter's own tests live there too.

import CTreeSitter
import Foundation
import Testing

private let queriesFolder = URL(filePath: #filePath)
  .deletingLastPathComponent()
  .appending(path: "../../../../Sources/Highlighting/Queries")
  .standardizedFileURL

@Test func everyVendoredLanguageHasQueriesAndEveryQueryFolderHasALanguage() throws {
  let folders = try FileManager.default.contentsOfDirectory(atPath: queriesFolder.path(percentEncoded: false))
    .filter { !$0.hasPrefix(".") }
  #expect(Set(folders) == Set(VendoredLanguage.allCases.map(\.rawValue)))
  #expect(VendoredLanguage.allCases.count == 27)
}

@Test(arguments: VendoredLanguage.allCases)
func grammarLoadsIntoTheVendoredCore(_ language: VendoredLanguage) throws {
  #expect(ts_language_abi_version(language.language) == language.abiVersion)
  let parser = try #require(ts_parser_new())
  defer { ts_parser_delete(parser) }
  #expect(ts_parser_set_language(parser, language.language))

  let text = "x\n"
  let tree = try #require(text.withCString { ts_parser_parse_string(parser, nil, $0, UInt32(strlen($0))) })
  defer { ts_tree_delete(tree) }
  #expect(ts_node_end_byte(ts_tree_root_node(tree)) <= 2)
}

@Test(arguments: VendoredLanguage.allCases)
func queriesCompileAgainstTheirGrammar(_ language: VendoredLanguage) throws {
  let folder = queriesFolder.appending(path: language.rawValue)
  let highlights = folder.appending(path: "highlights.scm")
  #expect(FileManager.default.fileExists(atPath: highlights.path(percentEncoded: false)))
  for kind in ["highlights", "injections"] {
    let url = folder.appending(path: "\(kind).scm")
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { continue }
    let source = try String(contentsOf: url, encoding: .utf8)
    let error = compileError(source, language: language.language)
    #expect(error == nil, "\(language.rawValue)/\(kind).scm: \(error ?? "")")
  }
}

/// Without Grammars/Patches/yaml-serialization-overflow.patch, this input makes the YAML
/// scanner write past tree-sitter's serialisation buffer. Core's assertion then aborts the
/// test process, so a crash here means the patch is missing.
@Test func yamlScannerSurvivesDeepNesting() throws {
  let text = (0..<3_000).map { String(repeating: "  ", count: $0) + "k\($0):" }.joined(separator: "\n")
  let parser = try #require(ts_parser_new())
  defer { ts_parser_delete(parser) }
  #expect(ts_parser_set_language(parser, VendoredLanguage.yaml.language))
  let tree = try #require(text.withCString { ts_parser_parse_string(parser, nil, $0, UInt32(strlen($0))) })
  defer { ts_tree_delete(tree) }
  #expect(ts_node_end_byte(ts_tree_root_node(tree)) == UInt32(text.utf8.count))
}

/// Returns a description of the first error in a query, or nil if it compiles.
private func compileError(_ source: String, language: OpaquePointer) -> String? {
  var offset: UInt32 = 0
  var errorType = TSQueryErrorNone
  let query = source.withCString { ts_query_new(language, $0, UInt32(strlen($0)), &offset, &errorType) }
  if let query {
    ts_query_delete(query)
    return nil
  }
  let utf8 = Array(source.utf8)
  let start = Int(min(offset, UInt32(utf8.count)))
  let excerpt = String(decoding: utf8[start..<min(start + 60, utf8.count)], as: UTF8.self)
  return "error \(errorType.rawValue) at byte \(offset): \(excerpt)"
}

import Testing

@testable import Highlighting

@Suite struct LanguageDetectionTests {
  @Test(arguments: [
    ("Sources/App.swift", LanguageID?.some(.swift)),
    ("web/App.tsx", .tsx),
    ("web/index.MTS", .typescript),
    ("lib/a.jsx", .javascript),
    ("Dockerfile", .dockerfile),
    ("docker/Dockerfile.dev", .dockerfile),
    ("api.dockerfile", .dockerfile),
    ("Makefile", .make),
    ("Gemfile", .ruby),
    ("Cargo.lock", .toml),
    ("Package.resolved", .json),
    ("include/a.h", .c),
    ("src/a.hpp", .cpp),
    ("App/Info.plist", .xml),
    ("README.md", .markdown),
    ("config/.zshrc", .bash),
    ("notes.txt", nil),
    ("snapshots/a.snap", nil),
    ("LICENSE", nil),
  ])
  func detectsByNameThenExtension(path: String, expected: LanguageID?) {
    #expect(LanguageDetection.language(path: path, firstLine: nil) == expected)
  }

  @Test(arguments: [
    ("#!/bin/sh", LanguageID?.some(.bash)),
    ("#!/usr/bin/env bash", .bash),
    ("#!/usr/bin/env -S zsh -e", .bash),
    ("#!/usr/bin/python3", .python),
    ("#!/usr/bin/env python3.12", .python),
    ("#!/usr/bin/env node", .javascript),
    ("#!/usr/bin/env ruby -w", .ruby),
    ("#!/usr/bin/swift", .swift),
    ("#!/usr/bin/env perl", nil),
    ("# not a shebang", nil),
  ])
  func detectsAShebangWhenNameAndExtensionDoNot(line: String, expected: LanguageID?) {
    #expect(LanguageDetection.language(path: "bin/tool", firstLine: line) == expected)
  }

  @Test func theExtensionWinsOverAShebang() {
    #expect(LanguageDetection.language(path: "run.py", firstLine: "#!/bin/sh") == .python)
  }

  @Test func injectionOnlyGrammarsAreNeverAFileLanguage() {
    for path in ["a.jsdoc", "a.regex", "a.markdown_inline"] {
      #expect(LanguageDetection.language(path: path, firstLine: nil) == nil)
    }
  }

  @Test(arguments: [
    ("swift", LanguageID?.some(.swift)),
    ("Swift", .swift),
    ("ts", .typescript),
    ("sh", .bash),
    ("console", .bash),
    ("python title=\"a.py\"", .python),
    ("{.rust}", .rust),
    ("rust,ignore", .rust),
    ("markdown_inline", .markdownInline),
    ("latex", nil),
    ("comment", nil),
  ])
  func resolvesInjectionNames(name: String, expected: LanguageID?) {
    #expect(LanguageDetection.injectedLanguage(named: name) == expected)
  }

  @Test func theLiveClientDetectsLanguages() {
    let client = HighlightClient.live()
    #expect(client.language("a/b.rs", nil) == .rust)
    #expect(client.language("bin/x", "#!/usr/bin/env bash") == .bash)
  }
}

import CTreeSitter
import TSBash
import TSC
import TSCPP
import TSCSS
import TSDiff
import TSDockerfile
import TSGo
import TSHTML
import TSJSDoc
import TSJSON
import TSJava
import TSJavaScript
import TSKotlin
import TSLua
import TSMake
import TSMarkdown
import TSMarkdownInline
import TSPython
import TSRegex
import TSRuby
import TSRust
import TSSwift
import TSTOML
import TSTSX
import TSTypeScript
import TSXML
import TSYAML

/// A vendored Tree-sitter grammar.
///
/// `@unchecked Sendable`: a `TSLanguage` is immutable static data that every thread may read. The Rust
/// binding marks it `Send + Sync`.
struct Grammar: @unchecked Sendable {
  let id: LanguageID
  /// The grammar's `TSLanguage`, which lives for the whole process.
  let language: OpaquePointer

  /// The grammar for a language, or nil if none is vendored.
  init?(_ id: LanguageID) {
    guard let load = Grammar.loaders[id.rawValue], let language = load() else { return nil }
    self.id = id
    self.language = OpaquePointer(language)
  }

  /// Every vendored grammar, by the folder name of its queries. Keep in sync with
  /// Packages/Grammars/grammars.json; a test checks that each one has queries.
  static let loaders: [String: @Sendable () -> UnsafeRawPointer?] = [
    "bash": { tree_sitter_bash() },
    "c": { tree_sitter_c() },
    "cpp": { tree_sitter_cpp() },
    "css": { tree_sitter_css() },
    "diff": { tree_sitter_diff() },
    "dockerfile": { tree_sitter_dockerfile() },
    "go": { tree_sitter_go() },
    "html": { tree_sitter_html() },
    "java": { tree_sitter_java() },
    "javascript": { tree_sitter_javascript() },
    "jsdoc": { tree_sitter_jsdoc() },
    "json": { tree_sitter_json() },
    "kotlin": { tree_sitter_kotlin() },
    "lua": { tree_sitter_lua() },
    "make": { tree_sitter_make() },
    "markdown": { tree_sitter_markdown() },
    "markdown_inline": { tree_sitter_markdown_inline() },
    "python": { tree_sitter_python() },
    "regex": { tree_sitter_regex() },
    "ruby": { tree_sitter_ruby() },
    "rust": { tree_sitter_rust() },
    "swift": { tree_sitter_swift() },
    "toml": { tree_sitter_toml() },
    "tsx": { tree_sitter_tsx() },
    "typescript": { tree_sitter_typescript() },
    "xml": { tree_sitter_xml() },
    "yaml": { tree_sitter_yaml() },
  ]
}

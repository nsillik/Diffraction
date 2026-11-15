import Foundation

extension LanguageID {
  public static let bash = LanguageID("bash")
  public static let c = LanguageID("c")
  public static let cpp = LanguageID("cpp")
  public static let css = LanguageID("css")
  public static let diff = LanguageID("diff")
  public static let dockerfile = LanguageID("dockerfile")
  public static let go = LanguageID("go")
  public static let html = LanguageID("html")
  public static let java = LanguageID("java")
  public static let javascript = LanguageID("javascript")
  public static let jsdoc = LanguageID("jsdoc")
  public static let json = LanguageID("json")
  public static let kotlin = LanguageID("kotlin")
  public static let lua = LanguageID("lua")
  public static let make = LanguageID("make")
  public static let markdown = LanguageID("markdown")
  public static let markdownInline = LanguageID("markdown_inline")
  public static let python = LanguageID("python")
  public static let regex = LanguageID("regex")
  public static let ruby = LanguageID("ruby")
  public static let rust = LanguageID("rust")
  public static let swift = LanguageID("swift")
  public static let toml = LanguageID("toml")
  public static let tsx = LanguageID("tsx")
  public static let typescript = LanguageID("typescript")
  public static let xml = LanguageID("xml")
  public static let yaml = LanguageID("yaml")
}

/// Picks a file's language, and resolves the language names that injection queries use.
enum LanguageDetection {
  /// A file's language: by its name, then its extension, then a shebang on its first line.
  /// Nil means the file is shown uncoloured.
  ///
  /// Only languages a file can be written in are returned. JSDoc, regex, and Markdown's inline grammar are
  /// only ever injected into other languages.
  static func language(path: String, firstLine: String?) -> LanguageID? {
    let name = (path as NSString).lastPathComponent.lowercased()
    if let language = byFileName[name] { return language }
    if name.hasPrefix("dockerfile.") || name.hasSuffix(".dockerfile") || name.hasPrefix("containerfile.") {
      return .dockerfile
    }
    let fileExtension = (name as NSString).pathExtension
    if !fileExtension.isEmpty, let language = byExtension[fileExtension] { return language }
    if let firstLine, firstLine.hasPrefix("#!") { return shebang(firstLine) }
    return nil
  }

  /// The language a shebang line names, such as `#!/usr/bin/env python3`.
  static func shebang(_ line: String) -> LanguageID? {
    let words = line.dropFirst(2).split(whereSeparator: \.isWhitespace)
    guard var program = words.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
    if program == "env" {
      // `env -S bash -e`: skip env's own options.
      guard let next = words.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
      program = String(next)
    }
    switch program {
    case "sh", "bash", "zsh", "dash", "ksh": return .bash
    case "node", "nodejs", "bun", "deno": return .javascript
    case "ruby": return .ruby
    case "swift": return .swift
    case "lua": return .lua
    case "make", "gmake": return .make
    default: return program.hasPrefix("python") ? .python : nil
    }
  }

  /// The language for a name in an injection query: a `#set! injection.language` value, or a Markdown
  /// fenced block's info string such as `ts` or `Swift`.
  static func injectedLanguage(named raw: some StringProtocol) -> LanguageID? {
    // An info string can carry attributes after the name, such as `swift title="x"`, `rust,ignore`, or
    // `{.python}`.
    let trimmed = raw.drop(while: { $0.isWhitespace || $0 == "{" || $0 == "." })
    let name = trimmed.prefix { !$0.isWhitespace && $0 != "," && $0 != "}" }.lowercased()
    if Grammar.loaders[name] != nil { return LanguageID(name) }
    return injectionAliases[name]
  }

  private static let byFileName: [String: LanguageID] = [
    "dockerfile": .dockerfile, "containerfile": .dockerfile,
    "makefile": .make, "gnumakefile": .make,
    ".bashrc": .bash, ".bash_profile": .bash, ".zshrc": .bash, ".zprofile": .bash, ".zshenv": .bash,
    ".profile": .bash, ".envrc": .bash,
    "gemfile": .ruby, "rakefile": .ruby, "podfile": .ruby, "fastfile": .ruby, "brewfile": .ruby,
    "appfile": .ruby, "dangerfile": .ruby,
    "cargo.lock": .toml, "uv.lock": .toml, "poetry.lock": .toml, "pipfile": .toml,
    "package.resolved": .json, ".swiftlint.yml": .yaml, ".clang-format": .yaml,
  ]

  private static let byExtension: [String: LanguageID] = [
    "swift": .swift, "swiftinterface": .swift,
    "ts": .typescript, "mts": .typescript, "cts": .typescript,
    "tsx": .tsx,
    "js": .javascript, "mjs": .javascript, "cjs": .javascript, "jsx": .javascript,
    "py": .python, "pyi": .python, "pyw": .python,
    "rs": .rust,
    "go": .go,
    "json": .json, "jsonc": .json, "json5": .json, "geojson": .json, "webmanifest": .json,
    "yml": .yaml, "yaml": .yaml,
    "md": .markdown, "markdown": .markdown, "mdx": .markdown,
    "sh": .bash, "bash": .bash, "zsh": .bash, "ksh": .bash, "command": .bash,
    "html": .html, "htm": .html, "xhtml": .html,
    "css": .css,
    // `.h` is ambiguous between C, C++, and Objective-C. It is coloured as C (see docs/tech-stack.md).
    "c": .c, "h": .c,
    "cc": .cpp, "cpp": .cpp, "cxx": .cpp, "c++": .cpp, "hpp": .cpp, "hh": .cpp, "hxx": .cpp, "ipp": .cpp,
    "inl": .cpp,
    "java": .java,
    "kt": .kotlin, "kts": .kotlin,
    "rb": .ruby, "rake": .ruby, "gemspec": .ruby, "podspec": .ruby,
    "toml": .toml,
    "lua": .lua,
    "mk": .make, "mak": .make,
    "diff": .diff, "patch": .diff,
    "xml": .xml, "plist": .xml, "svg": .xml, "xib": .xml, "storyboard": .xml, "xcscheme": .xml,
    "entitlements": .xml, "xcprivacy": .xml, "xsd": .xml, "xsl": .xml, "xslt": .xml, "csproj": .xml,
  ]

  private static let injectionAliases: [String: LanguageID] = [
    "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript, "node": .javascript,
    "ts": .typescript, "mts": .typescript, "cts": .typescript,
    "py": .python, "python3": .python,
    "rs": .rust,
    "golang": .go,
    "yml": .yaml,
    "md": .markdown,
    "sh": .bash, "shell": .bash, "zsh": .bash, "console": .bash, "shellscript": .bash, "shell-session": .bash,
    "c++": .cpp, "cc": .cpp, "cxx": .cpp, "hpp": .cpp,
    "h": .c,
    "kt": .kotlin, "kts": .kotlin,
    "rb": .ruby,
    "patch": .diff, "udiff": .diff,
    "docker": .dockerfile,
    "makefile": .make, "mk": .make,
    "svg": .xml, "plist": .xml, "xsd": .xml,
    "jsonc": .json, "json5": .json, "geojson": .json,
  ]
}

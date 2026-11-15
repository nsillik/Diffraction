import Foundation
import Dependencies
import Synchronization

/// A grammar with its compiled queries.
final class LanguageSupport: Sendable {
  let grammar: Grammar
  let highlights: CompiledQuery
  let injections: CompiledQuery?

  init(grammar: Grammar, highlights: CompiledQuery, injections: CompiledQuery?) {
    self.grammar = grammar
    self.highlights = highlights
    self.injections = injections
  }
}

/// Compiles each language's queries once, on first use, and shares them with every worker.
///
/// Query files ship as one folder resource of this module: `Queries/<language>/highlights.scm` and
/// `injections.scm`, written by `scripts/vendor-grammars.py`.
final class LanguageRegistry: Sendable {
  static let shared = LanguageRegistry()

  private let queriesFolder: URL?
  private let cache = Mutex<[LanguageID: LanguageSupport?]>([:])

  init(queriesFolder: URL? = Bundle.module.url(forResource: "Queries", withExtension: nil)) {
    self.queriesFolder = queriesFolder
  }

  /// The language's grammar and queries, or nil if it has no grammar or its queries do not compile.
  func support(for language: LanguageID) -> LanguageSupport? {
    if let cached = cache.withLock({ $0[language] }) { return cached }
    // Compile outside the lock, so workers that need different languages do not wait on each other.
    // Two workers may compile the same language at once; the first result stored wins.
    let compiled = compile(language)
    return cache.withLock { cache in
      if let existing = cache[language] { return existing }
      cache[language] = compiled
      return compiled
    }
  }

  private func compile(_ language: LanguageID) -> LanguageSupport? {
    guard let grammar = Grammar(language) else { return nil }
    guard let highlights = source(language, "highlights") else {
      reportIssue("No highlight queries for \(language) in \(queriesFolder?.path ?? "the module's resources")")
      return nil
    }
    do {
      return LanguageSupport(
        grammar: grammar,
        highlights: try CompiledQuery(source: highlights, grammar: grammar, kind: "highlights"),
        injections: try source(language, "injections").map { source throws(QueryError) in
          try CompiledQuery(source: source, grammar: grammar, kind: "injections")
        }
      )
    } catch {
      // The Grammars package's tests compile every query, so this means the resources are out of date.
      reportIssue(error.description)
      return nil
    }
  }

  private func source(_ language: LanguageID, _ kind: String) -> String? {
    guard let url = queriesFolder?.appending(path: "\(language.rawValue)/\(kind).scm") else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }
}

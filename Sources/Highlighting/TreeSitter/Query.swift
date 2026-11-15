import CTreeSitter
import Foundation

/// A query that failed to compile against its grammar.
struct QueryError: Error, CustomStringConvertible {
  let language: LanguageID
  let kind: String
  let description: String
}

/// A compiled `TSQuery`, plus what is precomputed from it: each capture's style, and each pattern's text
/// predicates and `#set!` properties.
///
/// The C library parses predicates but does not evaluate them, so this type does. It evaluates `#eq?`,
/// `#match?`, `#any-of?`, their `not-` and `any-` forms, and `#set!`. Other predicates, such as
/// `#is-not? local`, are treated as passing and listed in ``ignoredPredicates``.
///
/// `@unchecked Sendable`: a `TSQuery` is immutable once created and every worker reads it. Each worker
/// runs it with its own cursor. The Rust binding marks `Query` `Send + Sync`. `NSRegularExpression` is
/// immutable and safe to share.
final class CompiledQuery: @unchecked Sendable {
  let raw: OpaquePointer
  let captureNames: [String]
  /// The style for each capture, by capture index.
  let captureStyles: [HighlightStyle]
  /// Text predicates for each pattern, by pattern index.
  private let predicates: [[Predicate]]
  /// Whether each pattern is usable. A pattern with a regex that does not compile never matches.
  private let enabled: [Bool]
  /// `#set!` properties for each pattern, such as `injection.language`.
  let properties: [[String: String]]
  /// Predicate names that are treated as passing, for tests that watch for new ones.
  let ignoredPredicates: Set<String>
  /// Patterns disabled because a regex did not compile, with the regex.
  let disabledPatterns: [String]

  init(source: String, grammar: Grammar, kind: String) throws(QueryError) {
    var errorOffset: UInt32 = 0
    var errorType = TSQueryErrorNone
    let utf8 = Array(source.utf8)
    let query = utf8.withUnsafeBufferPointer { buffer in
      buffer.withMemoryRebound(to: CChar.self) {
        ts_query_new(grammar.language, $0.baseAddress, UInt32($0.count), &errorOffset, &errorType)
      }
    }
    guard let query else {
      let line = utf8.prefix(Int(errorOffset)).count { $0 == 0x0A } + 1
      let excerpt = String(decoding: utf8.dropFirst(Int(errorOffset)).prefix(60), as: UTF8.self)
      throw QueryError(
        language: grammar.id, kind: kind,
        description: "\(grammar.id)/\(kind).scm: error \(errorType.rawValue) at line \(line): \(excerpt)")
    }
    raw = query

    captureNames = (0..<ts_query_capture_count(query)).map { index in
      var length: UInt32 = 0
      let name = ts_query_capture_name_for_id(query, index, &length)!
      return String(decoding: UnsafeRawBufferPointer(start: name, count: Int(length)), as: UTF8.self)
    }
    captureStyles = captureNames.map(HighlightStyle.init(capture:))

    var predicates: [[Predicate]] = []
    var enabled: [Bool] = []
    var properties: [[String: String]] = []
    var ignored: Set<String> = []
    var disabled: [String] = []
    for pattern in 0..<ts_query_pattern_count(query) {
      let parsed = PatternPredicates(query: query, pattern: pattern)
      predicates.append(parsed.predicates)
      enabled.append(parsed.badRegexes.isEmpty)
      properties.append(parsed.properties)
      ignored.formUnion(parsed.ignored)
      disabled += parsed.badRegexes
    }
    self.predicates = predicates
    self.enabled = enabled
    self.properties = properties
    self.ignoredPredicates = ignored
    self.disabledPatterns = disabled
  }

  deinit {
    ts_query_delete(raw)
  }

  var patternCount: Int { predicates.count }

  func captureIndex(named names: String...) -> UInt32? {
    captureNames.firstIndex { names.contains($0) }.map(UInt32.init)
  }

  /// Whether a match passes its pattern's text predicates.
  func passes(_ match: TSQueryMatch, source: UnsafeBufferPointer<UInt8>) -> Bool {
    let pattern = Int(match.pattern_index)
    guard enabled[pattern] else { return false }
    for predicate in predicates[pattern] where !predicate.holds(in: match, source: source) {
      return false
    }
    return true
  }
}

/// One text predicate on a pattern.
private struct Predicate {
  enum Test {
    case equalCaptures(UInt32)
    case equalString([UInt8])
    case matches(NSRegularExpression)
    case anyOf(Set<[UInt8]>)
  }

  let capture: UInt32
  let test: Test
  let negated: Bool
  /// `any-` forms hold if any captured node passes. Plain forms need every captured node to pass.
  let any: Bool

  func holds(in match: TSQueryMatch, source: UnsafeBufferPointer<UInt8>) -> Bool {
    var sawNode = false
    for index in 0..<Int(match.capture_count) where match.captures[index].index == capture {
      sawNode = true
      let passed = evaluate(bytes(of: match.captures[index].node, in: source), in: match, source: source) != negated
      if any, passed { return true }
      if !any, !passed { return false }
    }
    // A predicate on a capture with no nodes, such as an optional one, holds.
    return !sawNode || !any
  }

  private func evaluate(
    _ text: Slice<UnsafeBufferPointer<UInt8>>, in match: TSQueryMatch, source: UnsafeBufferPointer<UInt8>
  ) -> Bool {
    switch test {
    case .equalCaptures(let other):
      for index in 0..<Int(match.capture_count) where match.captures[index].index == other {
        return text.elementsEqual(bytes(of: match.captures[index].node, in: source))
      }
      return false
    case .equalString(let value):
      return text.elementsEqual(value)
    case .anyOf(let values):
      return values.contains(Array(text))
    case .matches(let regex):
      let string = String(decoding: text, as: UTF8.self)
      return regex.firstMatch(in: string, range: NSRange(location: 0, length: string.utf16.count)) != nil
    }
  }

  private func bytes(of node: TSNode, in source: UnsafeBufferPointer<UInt8>) -> Slice<UnsafeBufferPointer<UInt8>> {
    let start = min(Int(ts_node_start_byte(node)), source.count)
    let end = min(max(Int(ts_node_end_byte(node)), start), source.count)
    return source[start..<end]
  }
}

/// Reads one pattern's predicate steps from the C query.
private struct PatternPredicates {
  var predicates: [Predicate] = []
  var properties: [String: String] = [:]
  var ignored: Set<String> = []
  var badRegexes: [String] = []

  init(query: OpaquePointer, pattern: UInt32) {
    var stepCount: UInt32 = 0
    guard let steps = ts_query_predicates_for_pattern(query, pattern, &stepCount) else { return }
    func string(_ id: UInt32) -> String {
      var length: UInt32 = 0
      let value = ts_query_string_value_for_id(query, id, &length)!
      return String(decoding: UnsafeRawBufferPointer(start: value, count: Int(length)), as: UTF8.self)
    }

    var index = 0
    while index < Int(stepCount) {
      var arguments: [TSQueryPredicateStep] = []
      while steps[index].type != TSQueryPredicateStepTypeDone {
        arguments.append(steps[index])
        index += 1
      }
      index += 1
      guard let first = arguments.first, first.type == TSQueryPredicateStepTypeString else { continue }
      let name = string(first.value_id)
      let rest = Array(arguments.dropFirst())
      func capture(_ position: Int) -> UInt32? {
        position < rest.count && rest[position].type == TSQueryPredicateStepTypeCapture ? rest[position].value_id : nil
      }
      func literal(_ position: Int) -> String? {
        position < rest.count && rest[position].type == TSQueryPredicateStepTypeString
          ? string(rest[position].value_id) : nil
      }
      let negated = name.hasPrefix("not-") || name.hasPrefix("any-not-")
      let any = name.hasPrefix("any-")

      switch name {
      case "eq?", "not-eq?", "any-eq?", "any-not-eq?":
        if let target = capture(0), let other = capture(1) {
          predicates.append(Predicate(capture: target, test: .equalCaptures(other), negated: negated, any: any))
        } else if let target = capture(0), let value = literal(1) {
          predicates.append(
            Predicate(capture: target, test: .equalString(Array(value.utf8)), negated: negated, any: any))
        }
      case "match?", "not-match?", "any-match?", "any-not-match?":
        guard let target = capture(0), let pattern = literal(1) else { continue }
        if let regex = try? NSRegularExpression(pattern: pattern) {
          predicates.append(Predicate(capture: target, test: .matches(regex), negated: negated, any: any))
        } else {
          badRegexes.append(pattern)
        }
      case "any-of?", "not-any-of?":
        guard let target = capture(0) else { continue }
        let values = Set((1..<max(1, rest.count)).compactMap(literal).map { Array($0.utf8) })
        predicates.append(Predicate(capture: target, test: .anyOf(values), negated: negated, any: false))
      case "set!":
        // `(#set! key value)`. The capture-scoped form `(#set! @capture key value)` is not used for
        // highlighting.
        if let key = literal(0) { properties[key] = literal(1) ?? "" }
      default:
        ignored.insert(name)
      }
    }
  }
}

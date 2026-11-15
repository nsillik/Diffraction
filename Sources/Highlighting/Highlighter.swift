import CTreeSitter
import Git

/// Limits for one highlight.
struct HighlightOptions: Sendable {
  /// The CPU time one file may use across parsing, queries, and injections. Several grammars take tens of
  /// seconds on hostile input, so the default is one second (see docs/tech-stack.md).
  var cpuLimit: Duration? = .seconds(1)
  /// How deep injections nest, such as Markdown, then a fenced JavaScript block, then a JSDoc comment.
  var maxInjectionDepth = 3
}

/// Highlights whole files. Not Sendable: it owns a parser and a query cursor, so each worker creates one
/// and reuses it for every file it takes.
final class Highlighter {
  private let parser = Parser()
  private let cursor = QueryCursor()
  private let registry: LanguageRegistry

  init(registry: LanguageRegistry = .shared) {
    self.registry = registry
  }

  /// A result for a request. Returns nil only when the task was cancelled.
  func result(for request: HighlightRequest, options: HighlightOptions) -> HighlightResult? {
    let lineCount = request.content.lineCount
    guard let language = request.key.language, let support = registry.support(for: language) else {
      return HighlightResult(key: request.key, text: .plain(lineCount: lineCount), outcome: .unsupportedLanguage)
    }
    do {
      let text = try highlight(request.content, support: support, options: options)
      return HighlightResult(key: request.key, text: text, outcome: .highlighted)
    } catch .timedOut {
      return HighlightResult(key: request.key, text: .plain(lineCount: lineCount), outcome: .timedOut)
    } catch {
      return nil
    }
  }

  /// Parses and highlights a whole file, with its injections.
  ///
  /// The content must be valid UTF-8, because runs are converted to UTF-16 offsets by counting lead bytes.
  /// `FileContent(id:decoding:)`, which the Git module uses, guarantees it. Debug builds check it.
  func highlight(
    _ content: FileContent, support: LanguageSupport, options: HighlightOptions
  ) throws(HighlightStop) -> HighlightedText {
    assert(String(validating: content.bytes, as: UTF8.self) != nil, "Highlighting needs valid UTF-8")
    let budget = Budget(cpuLimit: options.cpuLimit)
    let segments = try content.bytes.withUnsafeBufferPointer { source throws(HighlightStop) in
      // No ranges are given, so the parser cannot reject them.
      let tree = try parser.parse(source, grammar: support.grammar, budget: budget)!
      var spans: [Span] = []
      spans.reserveCapacity(source.count / 4)
      try collectHighlights(tree, support.highlights, source: source, range: nil, depth: 0, budget: budget, into: &spans)
      if let injections = support.injections {
        try inject(
          tree, injections, source: source, range: nil, depth: 1, options: options, budget: budget, into: &spans)
      }
      return Runs.flatten(&spans)
    }
    return Runs.highlightedText(segments, content: content)
  }

  // MARK: - Highlights

  private func collectHighlights(
    _ tree: SyntaxTree, _ query: CompiledQuery, source: UnsafeBufferPointer<UInt8>, range: Range<UInt32>?,
    depth: Int, budget: Budget, into spans: inout [Span]
  ) throws(HighlightStop) {
    cursor.run(query, on: tree, range: range, budget: budget)
    let styles = query.captureStyles
    while let match = cursor.nextMatch() {
      guard query.passes(match, source: source) else { continue }
      for index in 0..<Int(match.capture_count) {
        let capture = match.captures[index]
        let style = styles[Int(capture.index)]
        let start = ts_node_start_byte(capture.node)
        let end = ts_node_end_byte(capture.node)
        guard style != .none, end > start else { continue }
        spans.append(Span(start: start, end: end, depth: depth, pattern: Int(match.pattern_index), style: style))
      }
    }
    try budget.check()
  }

  // MARK: - Injections

  private struct Injection {
    var support: LanguageSupport
    var ranges: [TSRange]
  }

  /// Parses each injected language in the ranges its injection query captures, and adds its highlights on
  /// top of the outer file's.
  private func inject(
    _ tree: SyntaxTree, _ query: CompiledQuery, source: UnsafeBufferPointer<UInt8>, range: Range<UInt32>?,
    depth: Int, options: HighlightOptions, budget: Budget, into spans: inout [Span]
  ) throws(HighlightStop) {
    guard depth <= options.maxInjectionDepth,
      let contentCapture = query.captureIndex(named: "injection.content", "content")
    else { return }
    let languageCapture = query.captureIndex(named: "injection.language", "language")

    // Collect every injection first, because the cursor is reused for the injected highlights.
    var separate: [Injection] = []
    var combined: [LanguageID: Injection] = [:]
    var combinedOrder: [LanguageID] = []
    cursor.run(query, on: tree, range: range, budget: budget)
    while let match = cursor.nextMatch() {
      guard query.passes(match, source: source) else { continue }
      let properties = query.properties[Int(match.pattern_index)]
      var languageName = properties["injection.language"]
      var contentNodes: [TSNode] = []
      for index in 0..<Int(match.capture_count) {
        let capture = match.captures[index]
        if capture.index == contentCapture { contentNodes.append(capture.node) }
        if capture.index == languageCapture {
          let start = Int(ts_node_start_byte(capture.node))
          let end = Int(ts_node_end_byte(capture.node))
          languageName = String(decoding: source[start..<max(start, end)], as: UTF8.self)
        }
      }
      guard let languageName, !contentNodes.isEmpty,
        let language = LanguageDetection.injectedLanguage(named: languageName),
        let support = registry.support(for: language)
      else { continue }
      let includeChildren = properties["injection.include-children"] != nil
      let ranges = contentNodes.flatMap { Highlighter.ranges(of: $0, includeChildren: includeChildren) }
      guard !ranges.isEmpty else { continue }
      if properties["injection.combined"] != nil {
        if combined[language] == nil { combinedOrder.append(language) }
        combined[language, default: Injection(support: support, ranges: [])].ranges += ranges
      } else {
        separate.append(Injection(support: support, ranges: ranges))
      }
    }
    try budget.check()

    for injection in separate + combinedOrder.compactMap({ combined[$0] }) {
      let ranges = injection.ranges.sorted { $0.start_byte < $1.start_byte }
      guard let injected = try parser.parse(source, grammar: injection.support.grammar, ranges: ranges, budget: budget)
      else { continue }
      let span = ranges.first!.start_byte..<ranges.last!.end_byte
      try collectHighlights(
        injected, injection.support.highlights, source: source, range: span, depth: depth, budget: budget,
        into: &spans)
      if let nested = injection.support.injections {
        try inject(
          injected, nested, source: source, range: span, depth: depth + 1, options: options, budget: budget,
          into: &spans)
      }
    }
  }

  /// A node's range, minus its named children's ranges unless `includeChildren` is set.
  ///
  /// Only named children are excluded. tree-sitter-highlight excludes every child, but the Markdown block
  /// grammar gives `inline` nodes anonymous children such as `*` and `` ` ``, and excluding those hides all
  /// emphasis and code spans from the inline grammar. The Markdown grammar's own binding skips only named
  /// children too (bindings/rust/parser.rs).
  static func ranges(of node: TSNode, includeChildren: Bool) -> [TSRange] {
    var startByte = ts_node_start_byte(node)
    var startPoint = ts_node_start_point(node)
    let endByte = ts_node_end_byte(node)
    let endPoint = ts_node_end_point(node)
    func range(_ fromByte: UInt32, _ fromPoint: TSPoint, _ toByte: UInt32, _ toPoint: TSPoint) -> TSRange {
      TSRange(start_point: fromPoint, end_point: toPoint, start_byte: fromByte, end_byte: toByte)
    }
    if includeChildren || ts_node_named_child_count(node) == 0 {
      return endByte > startByte ? [range(startByte, startPoint, endByte, endPoint)] : []
    }
    var result: [TSRange] = []
    // A tree cursor visits the children in one pass. `ts_node_named_child` restarts from the first child.
    var walker = ts_tree_cursor_new(node)
    defer { ts_tree_cursor_delete(&walker) }
    guard ts_tree_cursor_goto_first_child(&walker) else { return [range(startByte, startPoint, endByte, endPoint)] }
    repeat {
      let child = ts_tree_cursor_current_node(&walker)
      guard ts_node_is_named(child) else { continue }
      let childStart = ts_node_start_byte(child)
      if childStart > startByte {
        result.append(range(startByte, startPoint, childStart, ts_node_start_point(child)))
      }
      if ts_node_end_byte(child) > startByte {
        startByte = ts_node_end_byte(child)
        startPoint = ts_node_end_point(child)
      }
    } while ts_tree_cursor_goto_next_sibling(&walker)
    if endByte > startByte {
      result.append(range(startByte, startPoint, endByte, endPoint))
    }
    return result
  }
}

/// Owns a `TSQueryCursor`. Not Sendable: each highlighter owns one.
final class QueryCursor {
  private let raw: OpaquePointer = ts_query_cursor_new()
  /// The cursor keeps a pointer to its options until the next run, so they live here.
  private let options = UnsafeMutablePointer<TSQueryCursorOptions>.allocate(capacity: 1)
  /// The tree being queried. Matches hold nodes that point into it, so the cursor keeps it alive.
  private var tree: SyntaxTree?

  deinit {
    ts_query_cursor_delete(raw)
    options.deallocate()
  }

  /// Starts running a query over a tree, optionally limited to a byte range. The tree stays alive until the
  /// next run.
  func run(_ query: CompiledQuery, on tree: SyntaxTree, range: Range<UInt32>?, budget: Budget) {
    self.tree = tree
    _ = ts_query_cursor_set_byte_range(raw, range?.lowerBound ?? 0, range?.upperBound ?? .max)
    options.initialize(
      to: TSQueryCursorOptions(
        payload: budget.unretained,
        progress_callback: { state in Budget.from(state!.pointee.payload).shouldStop() }
      ))
    ts_query_cursor_exec_with_options(raw, query.raw, tree.rootNode, options)
  }

  /// The next match, or nil at the end or when the budget stops the query.
  func nextMatch() -> TSQueryMatch? {
    var match = TSQueryMatch()
    return ts_query_cursor_next_match(raw, &match) ? match : nil
  }
}

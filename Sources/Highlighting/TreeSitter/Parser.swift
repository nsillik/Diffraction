import CTreeSitter

/// A syntax tree. Trees are discarded after highlighting, because a tree costs 17 to 72 times the size
/// of its text (see docs/tech-stack.md). Not Sendable: a tree lives inside one highlight.
final class SyntaxTree {
  let raw: OpaquePointer

  init(raw: OpaquePointer) {
    self.raw = raw
  }

  deinit {
    ts_tree_delete(raw)
  }

  var rootNode: TSNode { ts_tree_root_node(raw) }
}

/// Owns a `TSParser`. Not Sendable: each worker owns one and reuses it for every file it highlights.
final class Parser {
  private let raw: OpaquePointer

  init() {
    raw = ts_parser_new()
  }

  deinit {
    ts_parser_delete(raw)
  }

  /// Parses UTF-8 text, or only the given ranges of it for an injected language.
  ///
  /// - Returns: The tree, or nil if Tree-sitter rejects the ranges, such as ranges that overlap or are out
  ///   of order. The caller skips that injection rather than parse the whole file in the wrong language.
  /// - Throws: ``HighlightStop`` when the budget runs out or the task is cancelled.
  func parse(
    _ source: UnsafeBufferPointer<UInt8>,
    grammar: Grammar,
    ranges: [TSRange] = [],
    budget: Budget
  ) throws(HighlightStop) -> SyntaxTree? {
    // Grammars are checked against the core's ABI by the Grammars package's tests, so this cannot fail
    // for a vendored grammar.
    precondition(ts_parser_set_language(raw, grammar.language), "Tree-sitter rejected the \(grammar.id) grammar")
    let rangesAccepted = ranges.withUnsafeBufferPointer { buffer in
      ts_parser_set_included_ranges(raw, buffer.baseAddress, UInt32(buffer.count))
    }
    guard rangesAccepted else {
      _ = ts_parser_set_included_ranges(raw, nil, 0)
      return nil
    }

    var reader = SourceReader(base: source.baseAddress, count: UInt32(source.count))
    let tree = withUnsafeMutablePointer(to: &reader) { readerPointer in
      let input = TSInput(
        payload: UnsafeMutableRawPointer(readerPointer),
        read: { payload, byteIndex, _, bytesRead in
          let reader = payload!.assumingMemoryBound(to: SourceReader.self).pointee
          guard let base = reader.base, byteIndex < reader.count else {
            bytesRead!.pointee = 0
            return SourceReader.empty
          }
          bytesRead!.pointee = reader.count - byteIndex
          return UnsafeRawPointer(base + Int(byteIndex)).assumingMemoryBound(to: CChar.self)
        },
        encoding: TSInputEncodingUTF8,
        decode: nil
      )
      let options = TSParseOptions(
        payload: budget.unretained,
        progress_callback: { state in Budget.from(state!.pointee.payload).shouldStop() }
      )
      return ts_parser_parse_with_options(raw, nil, input, options)
    }
    guard let tree else {
      // A stopped parse keeps state for resuming it. Reset so the next file starts clean.
      ts_parser_reset(raw)
      throw budget.stop ?? .cancelled
    }
    return SyntaxTree(raw: tree)
  }
}

/// The text Tree-sitter reads, passed to its C read callback.
private struct SourceReader {
  var base: UnsafePointer<UInt8>?
  var count: UInt32

  /// Returned at the end of the text. A string literal's storage lives for the whole process.
  static var empty: UnsafePointer<CChar> {
    UnsafeRawPointer(("" as StaticString).utf8Start).assumingMemoryBound(to: CChar.self)
  }
}

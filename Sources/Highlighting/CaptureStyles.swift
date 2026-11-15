extension HighlightStyle {
  /// The style for a query capture name, such as `keyword.return` or `string.special.regex`.
  ///
  /// It tries the full dotted name, then each shorter prefix. Queries mix tree-sitter-highlight's names with
  /// nvim-treesitter's, including both the older `text.*` and the newer `markup.*` names, so the table
  /// covers both. Names starting with `_` are a query's private helpers and get no style.
  init(capture name: String) {
    if name.hasPrefix("_") {
      self = .none
      return
    }
    var key = Substring(name)
    while true {
      if let style = HighlightStyle.captureTable[key] {
        self = style
        return
      }
      guard let dot = key.lastIndex(of: ".") else {
        self = .none
        return
      }
      key = key[..<dot]
    }
  }

  private static let captureTable: [Substring: HighlightStyle] = [
    "comment": .comment,
    "keyword": .keyword, "conditional": .keyword, "repeat": .keyword, "include": .keyword,
    "exception": .keyword, "storageclass": .keyword, "preproc": .keyword, "define": .keyword,
    "type.qualifier": .keyword,
    "operator": .operator, "punctuation.special": .operator,
    "punctuation": .punctuation, "tag.delimiter": .punctuation,
    "string": .string, "character": .string, "constant.character": .string,
    "string.escape": .stringEscape, "escape": .stringEscape,
    "string.special": .stringSpecial, "string.regex": .stringSpecial, "string.regexp": .stringSpecial,
    "number": .number, "float": .number, "constant.numeric": .number,
    "constant": .constant,
    "boolean": .constantBuiltin, "constant.builtin": .constantBuiltin,
    "function": .function, "method": .function,
    "function.builtin": .functionBuiltin, "function.macro": .functionBuiltin, "macro": .functionBuiltin,
    "type": .type,
    "type.builtin": .typeBuiltin,
    "variable": .variable,
    "variable.builtin": .variableBuiltin,
    "variable.parameter": .parameter, "parameter": .parameter,
    "property": .property, "field": .property, "variable.member": .property,
    "attribute": .attribute, "annotation": .attribute, "decorator": .attribute, "tag.attribute": .attribute,
    "tag": .tag, "tag.error": .error,
    "label": .label,
    "namespace": .namespace, "module": .namespace,
    "constructor": .constructor,
    "embedded": .embedded,
    "error": .error,
    "text.title": .heading, "markup.heading": .heading,
    "text.emphasis": .emphasis, "markup.italic": .emphasis,
    "text.strong": .strong, "markup.bold": .strong, "markup.strong": .strong,
    "text.uri": .link, "text.reference": .link, "markup.link": .link,
    "text.literal": .raw, "markup.raw": .raw,
    "markup.list": .listMarker, "punctuation.list_marker": .listMarker,
    "markup.quote": .quote, "text.quote": .quote,
    "text.diff.add": .inserted, "diff.plus": .inserted, "markup.inserted": .inserted, "addition": .inserted,
    "text.diff.delete": .deleted, "diff.minus": .deleted, "markup.deleted": .deleted, "deletion": .deleted,
    // Explicitly default text, which hides an outer capture.
    "none": .plain, "text": .plain,
    // Not highlights.
    "spell": .none, "nospell": .none, "injection": .none, "local": .none, "conceal": .none,
  ]
}

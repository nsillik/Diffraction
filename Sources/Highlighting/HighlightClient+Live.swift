extension HighlightClient {
  /// Highlights with Tree-sitter, one worker per performance core, and caches results by key.
  ///
  /// Each call to `highlight` starts its own workers. Cached results are yielded first, in request order.
  static func live(
    cache: HighlightCache = HighlightCache(retention: .shared),
    options: HighlightOptions = HighlightOptions(),
    width: Int = HighlightPool.defaultWidth
  ) -> HighlightClient {
    HighlightClient(
      language: { path, firstLine in LanguageDetection.language(path: path, firstLine: firstLine) },
      highlight: { requests in
        HighlightPool.run(requests, width: width, options: options, cache: cache)
      }
    )
  }
}

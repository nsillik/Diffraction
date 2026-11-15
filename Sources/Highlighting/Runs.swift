import Git

/// One capture from a query: a byte range of the file with a style.
struct Span: Equatable {
  var start: UInt32
  var end: UInt32
  /// The injection depth in the high 16 bits and the pattern index in the low 16, so sorting by it puts
  /// outer layers before injected ones, and earlier patterns before later ones.
  var order: UInt32
  var style: HighlightStyle

  init(start: UInt32, end: UInt32, depth: Int, pattern: Int, style: HighlightStyle) {
    self.start = start
    self.end = end
    self.order = UInt32(depth) << 16 | UInt32(min(pattern, 0xFFFF))
    self.style = style
  }

  var depth: UInt32 { order >> 16 }
}

/// A non-overlapping, coloured byte range of the file.
struct Segment: Equatable {
  var start: UInt32
  var end: UInt32
  var style: HighlightStyle
}

enum Runs {
  /// Turns nested and duplicated captures into non-overlapping segments, sorted by start.
  ///
  /// - An inner capture wins over the capture around it.
  /// - For the same range in the same layer, the last pattern wins. tree-sitter-highlight 0.27 does this,
  ///   and upstream queries rely on it: `(identifier) @variable` comes first and specific rules after it.
  /// - An injected layer sits inside its parent's captures, so it wins over them.
  /// - `plain` leaves its range uncoloured, hiding an outer capture.
  static func flatten(_ spans: inout [Span]) -> [Segment] {
    spans.sort { a, b in
      if a.start != b.start { return a.start < b.start }
      if a.end != b.end { return a.end > b.end }
      return a.order < b.order
    }
    var segments: [Segment] = []
    segments.reserveCapacity(spans.count)
    var open: [Span] = []
    var position: UInt32 = 0

    func emit(_ start: UInt32, _ end: UInt32, _ style: HighlightStyle) {
      guard end > start, style != .plain, style != .none else { return }
      if let last = segments.last, last.end == start, last.style == style {
        segments[segments.count - 1].end = end
      } else {
        segments.append(Segment(start: start, end: end, style: style))
      }
    }

    for var span in spans {
      while let top = open.last, top.end <= span.start {
        emit(position, top.end, top.style)
        position = max(position, top.end)
        open.removeLast()
      }
      if let top = open.last {
        if top.start == span.start, top.end == span.end, top.depth == span.depth {
          open[open.count - 1] = span
          continue
        }
        emit(position, span.start, top.style)
        // A capture that crosses its parent's end is clamped to the parent.
        span.end = min(span.end, top.end)
      }
      position = max(position, span.start)
      open.append(span)
    }
    while let top = open.popLast() {
      emit(position, top.end, top.style)
      position = max(position, top.end)
    }
    return segments
  }

  /// Splits byte segments into each line's runs, with offsets in UTF-16 code units from the line's start.
  /// Line endings are never coloured, and CRLF lines colour the same as LF lines.
  static func highlightedText(_ segments: [Segment], content: FileContent) -> HighlightedText {
    let lineCount = content.lineCount
    var lineRunStart: [UInt32] = [0]
    lineRunStart.reserveCapacity(lineCount + 1)
    var runs: [StyleRun] = []
    runs.reserveCapacity(segments.count + segments.count / 8)

    content.bytes.withUnsafeBufferPointer { bytes in
      var first = 0
      for line in stride(from: 1, through: lineCount, by: 1) {
        let range = content.lineBytes(line)
        let lineStart = UInt32(range.startIndex)
        let lineEnd = UInt32(range.endIndex)
        while first < segments.count, segments[first].end <= lineStart { first += 1 }

        var byte = Int(lineStart)
        var utf16: UInt32 = 0
        func advance(to target: UInt32) -> UInt32 {
          while byte < Int(target) {
            let lead = bytes[byte]
            // Count lead bytes only: a four-byte sequence is two UTF-16 units, every other sequence one.
            if lead & 0xC0 != 0x80 { utf16 += lead >= 0xF0 ? 2 : 1 }
            byte += 1
          }
          return utf16
        }

        var index = first
        while index < segments.count, segments[index].start < lineEnd {
          let segment = segments[index]
          let start = max(segment.start, lineStart)
          let end = min(segment.end, lineEnd)
          if end > start {
            let from = advance(to: start)
            let to = advance(to: end)
            runs.append(StyleRun(start: from, length: to - from, style: segment.style))
          }
          index += 1
        }
        lineRunStart.append(UInt32(runs.count))
      }
    }
    return HighlightedText(lineCount: lineCount, lineRunStart: lineRunStart, runs: runs)
  }
}

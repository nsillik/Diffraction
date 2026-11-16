import Foundation
import Git
import ReviewStore

/// A review as an agent reads it. Encoded as JSON for the CLI's `--json`.
public struct ReviewReport: Encodable, Sendable, Equatable {
  public var id: String
  public var worktree: String
  public var comparison: String
  public var base: String
  public var round: Int
  public var open: [String]
  public var addressed: [String]
  public var resolved: [String]
  public var threads: [ThreadReport]
  public var otherOpenReviews: [String]

  init(review: Review, round: Int, threads: [ThreadReport], otherOpenReviews: [String]) {
    id = review.id.description
    worktree = review.worktree
    comparison = review.parsedComparison?.title ?? review.comparison
    base = review.base
    self.round = round
    open = threads.filter { $0.status == "open" }.map(\.id)
    addressed = threads.filter { $0.status == "addressed" }.map(\.id)
    resolved = threads.filter { $0.status == "resolved" }.map(\.id)
    self.threads = threads
    self.otherOpenReviews = otherOpenReviews
  }

  enum CodingKeys: String, CodingKey {
    case id, worktree, comparison, base, round, open, addressed, resolved, threads
    case otherOpenReviews = "other_open_reviews"
  }
}

/// One thread: the comment, where it points now, its code, and its replies.
public struct ThreadReport: Encodable, Sendable, Equatable {
  public var id: String
  public var scope: String
  public var path: String?
  public var side: String?
  /// The lines the comment was written on.
  public var lines: LineSpan?
  public var status: String
  public var comment: String
  public var quotedLines: [String]?
  public var codeNow: CodeNow?
  public var diffContext: [DiffLine]?
  public var replies: [ReplyReport]

  enum CodingKeys: String, CodingKey {
    case id, scope, path, side, lines, status, comment, replies
    case quotedLines = "quoted_lines"
    case codeNow = "code_now"
    case diffContext = "diff_context"
  }
}

public struct LineSpan: Encodable, Sendable, Equatable {
  public var start: Int
  public var end: Int

  init(_ range: ClosedRange<Int>) {
    start = range.lowerBound
    end = range.upperBound
  }

  var text: String { start == end ? "\(start)" : "\(start)\u{2013}\(end)" }
}

/// Whether the commented code is still there, and where.
public struct CodeNow: Encodable, Sendable, Equatable {
  /// `unchanged`, `moved`, `changed`, `outdated`, `file_gone`, or `unknown` when the code cannot be read.
  public var status: String
  public var lines: LineSpan?
}

/// One line of the diff around a comment.
public struct DiffLine: Encodable, Sendable, Equatable {
  /// ` ` for context, `+` added, `-` removed, `…` for unchanged lines left out.
  public var marker: String
  public var old: Int?
  public var new: Int?
  public var text: String
  /// Whether the comment points at this line.
  public var commented: Bool
}

public struct ReplyReport: Encodable, Sendable, Equatable {
  public var author: String
  public var body: String
}

/// What a write changed, and which comments in the review are still open.
public struct WriteReport: Encodable, Sendable, Equatable {
  public struct Entry: Encodable, Sendable, Equatable {
    public var id: String
    public var status: String
  }

  public var reviewID: String
  public var updated: [Entry]
  public var stillOpen: [String]

  enum CodingKeys: String, CodingKey {
    case updated
    case reviewID = "review_id"
    case stillOpen = "still_open"
  }
}

/// One review in `diffraction review list`.
public struct ReviewSummary: Encodable, Sendable, Equatable {
  public var id: String
  public var worktree: String
  public var comparison: String
  public var open: Int
  public var addressed: Int
  public var resolved: Int
  public var drafts: Int
  public var closed: Bool
  public var created: Date

  init(review: Review, threads: [ReviewThread]) {
    id = review.id.description
    worktree = review.worktree
    comparison = review.parsedComparison?.title ?? review.comparison
    let sent = threads.filter { !$0.comment.isDraft }
    open = sent.count { $0.comment.status == .open }
    addressed = sent.count { $0.comment.status == .addressed }
    resolved = sent.count { $0.comment.status == .resolved }
    drafts = threads.count { $0.comment.isDraft }
    closed = review.closedAt != nil
    created = review.createdAt
  }
}

// MARK: - Code context

/// The current diff of a review's comparison, for placing comments and showing their code.
///
/// It is the diff the app would show: the comparison resolved again in the review's worktree, with new
/// working-tree sides rebuilt from the base and the patch.
struct CodeContext: Sendable {
  var document: DiffDocument?
  var repository: Repository?
  var git: Git?
  var store: ReviewStore
  var review: Review
  var contents: [ObjectID: FileContent] = [:]
  var storedVersions: [ObjectID: FileContent] = [:]

  /// Rows of context on each side of the commented lines.
  static let contextRows = 3

  /// Loads the current diff, the text of each file the threads' line comments are on, and each comment's
  /// stored version. Without git, or if the worktree is gone, the threads have no code context.
  @concurrent
  static func load(for review: Review, threads: [ReviewThread], git: Git?, store: ReviewStore) async -> CodeContext {
    var context = CodeContext(store: store, review: review)
    if let git, let comparison = review.parsedComparison,
      var repository = try? await git.locateRepository(at: review.worktree)
    {
      // The review's pinned base, as the app shows it, so the agent's own commits change nothing here.
      if comparison == .workingTree || comparison == .staged { repository.pinnedBase = ObjectID(validating: review.base) }
      guard let document = try? await git.loadDocument(comparison, in: repository) else {
        await context.loadTexts(for: threads)
        return context
      }
      context.git = git
      context.repository = repository
      context.document = document
    }
    await context.loadTexts(for: threads)
    return context
  }

  func report(_ thread: ReviewThread) -> ThreadReport {
    let comment = thread.comment
    var report = ThreadReport(
      id: comment.id.description, scope: comment.scope.rawValue, path: comment.path, side: comment.side?.rawValue,
      lines: comment.lines.map(LineSpan.init), status: comment.status.rawValue, comment: comment.body,
      quotedLines: comment.quotedLines.map { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) },
      codeNow: nil, diffContext: nil,
      replies: thread.replies.map { ReplyReport(author: $0.author.rawValue, body: $0.body) })
    guard comment.scope == .line else { return report }
    let (now, context) = place(comment)
    report.codeNow = now
    report.diffContext = context
    return report
  }

  /// Where a line comment's code is now, and the diff around it.
  private func place(_ comment: Comment) -> (CodeNow, [DiffLine]?) {
    guard let document, let path = comment.path, let side = comment.side, let lines = comment.lines,
      let version = comment.fileVersion.flatMap(ObjectID.init(validating:))
    else { return (CodeNow(status: "unknown", lines: nil), nil) }
    guard let fileIndex = document.files.firstIndex(where: { $0.path == path }) else {
      return (CodeNow(status: "file_gone", lines: nil), nil)
    }
    let file = document.files[fileIndex]
    let current = text(of: file, side: side.diffSide)
    guard let stored = storedVersions[version] else { return (CodeNow(status: "unknown", lines: nil), nil) }
    let anchor = Reanchoring.anchor(lines: lines, in: stored, to: current)
    let status =
      switch anchor.status {
      case .current: "unchanged"
      case .moved: "moved"
      case .changed: "changed"
      case .outdated: current == nil ? "file_gone" : "outdated"
      }
    guard let span = anchor.lines else { return (CodeNow(status: status, lines: nil), nil) }
    return (
      CodeNow(status: status, lines: LineSpan(span)),
      diff(around: span, side: side.diffSide, in: document, file: fileIndex)
    )
  }

  private func text(of file: DiffFile, side: DiffSide) -> FileContent? {
    guard let blob = file.side(side)?.blob else { return nil }
    return contents[blob]
  }

  /// The file's rows around the commented lines, as a unified diff: each run of changes lists its removed
  /// lines, then its added ones.
  private func diff(around span: ClosedRange<Int>, side: DiffSide, in document: DiffDocument, file: Int) -> [DiffLine]? {
    let rows = document.files[file].rows
    let old = text(of: document.files[file], side: .old)
    let new = text(of: document.files[file], side: .new)
    let marked = rows.filter { span.contains(document.rows[$0].cell(on: side)?.line ?? -1) }
    guard let first = marked.first, let last = marked.last else { return nil }
    let window = max(rows.lowerBound + 1, first - Self.contextRows)...min(rows.upperBound - 1, last + Self.contextRows)
    var lines: [DiffLine] = []
    var removed: [DiffLine] = []
    var added: [DiffLine] = []
    func flush() {
      lines += removed + added
      removed = []
      added = []
    }
    for index in window {
      let row = document.rows[index]
      switch row.kind {
      case .context:
        flush()
        let commented = span.contains(row.line(on: side) ?? -1)
        var text = ""
        if let line = row.newLine, let new, line <= new.lineCount {
          text = new.line(line)
        } else if let line = row.oldLine, let old, line <= old.lineCount {
          text = old.line(line)
        }
        lines.append(DiffLine(marker: " ", old: row.oldLine, new: row.newLine, text: text, commented: commented))
      case .change:
        if let line = row.oldLine {
          let text = old.flatMap { line <= $0.lineCount ? $0.line(line) : nil } ?? ""
          removed.append(DiffLine(marker: "-", old: line, new: nil, text: text, commented: side == .old && span.contains(line)))
        }
        if let line = row.newLine {
          let text = new.flatMap { line <= $0.lineCount ? $0.line(line) : nil } ?? ""
          added.append(DiffLine(marker: "+", old: nil, new: line, text: text, commented: side == .new && span.contains(line)))
        }
      case .collapsed:
        flush()
        lines.append(DiffLine(marker: "\u{2026}", old: nil, new: nil, text: "unchanged lines", commented: false))
      case .fileHeader, .notice:
        continue
      }
    }
    flush()
    return lines
  }
}

extension CodeContext {
  /// Loads both sides of every file with line comments, and each comment's stored version.
  mutating func loadTexts(for threads: [ReviewThread]) async {
    if let git, let repository, let document {
      let cache = ContentCache()
      let paths = Set(threads.compactMap { $0.comment.scope == .line ? $0.comment.path : nil })
      for file in document.files where paths.contains(file.path) {
        for side in DiffSide.allCases where file.side(side)?.blob != nil {
          let request = ContentRequest(comparison: document.comparison, file: file, side: side)
          if let content = try? await git.content(request, in: repository, cache: cache) {
            contents[content.id] = content
          }
        }
      }
    }
    let folder = store.objects.directory(for: review)
    for thread in threads {
      guard let version = thread.comment.fileVersion.flatMap(ObjectID.init(validating:)), storedVersions[version] == nil,
        let bytes = try? store.objects.readBlob(version, from: folder)
      else { continue }
      storedVersions[version] = FileContent(id: version, decoding: bytes)
    }
  }
}

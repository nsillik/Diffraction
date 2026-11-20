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
  /// The round in which the user approved the changes, if the latest round is an approval. Nothing more was
  /// asked for then, beyond a note sent with it.
  public var approvedRound: Int?
  /// The latest checkpoint, if the user marked the code reviewed after the latest round they sent: they had
  /// reviewed the code as it was then and asked for nothing (issue #63).
  public var checkpointRound: Int?
  public var open: [String]
  public var addressed: [String]
  public var resolved: [String]
  public var threads: [ThreadReport]
  public var otherOpenReviews: [String]

  init(
    review: Review, round: Int, approvedRound: Int? = nil, checkpointRound: Int? = nil, threads: [ThreadReport],
    otherOpenReviews: [String]
  ) {
    id = review.id.description
    worktree = review.worktree
    comparison = review.parsedComparison?.title ?? review.comparison
    base = review.base
    self.round = round
    self.approvedRound = approvedRound
    self.checkpointRound = checkpointRound
    open = threads.filter { $0.status == "open" }.map(\.id)
    addressed = threads.filter { $0.status == "addressed" }.map(\.id)
    resolved = threads.filter { $0.status == "resolved" }.map(\.id)
    self.threads = threads
    self.otherOpenReviews = otherOpenReviews
  }

  enum CodingKeys: String, CodingKey {
    case id, worktree, comparison, base, round, open, addressed, resolved, threads
    case approvedRound = "approved_round"
    case checkpointRound = "checkpoint_round"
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
  /// For a file comment on a file the diff does not show as text, what the file is, such as "A PNG image
  /// stored in Git LFS, 12 KB (sha256 a003639), was 10 KB (sha256 5f2c1e0)." (issue #71).
  public var file: String?
  public var replies: [ReplyReport]
  /// Who wrote the thread's latest message, `user` or `agent`. When it is the user, that message is the one
  /// to answer.
  public var latestFrom: String

  enum CodingKeys: String, CodingKey {
    case id, scope, path, side, lines, status, comment, replies, file
    case latestFrom = "latest_from"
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
  /// The file the code is in now, when it moved to another file or the file was renamed.
  public var path: String?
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
  /// Whether the latest round approved the changes.
  public var approved: Bool
  public var closed: Bool
  public var created: Date

  init(review: Review, threads: [ReviewThread], approved: Bool = false) {
    self.approved = approved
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
  /// The other changed files rule 5 searches, made once per load so each is squeezed once.
  var elsewhere: [Reanchoring.OtherFile] = []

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
      if comparison == .workingTree || comparison == .staged, let base = ObjectID(validating: review.base) {
        repository.pinnedBase = base
        // A base replayed after a rebase lives in the review's folder (issue #60).
        let folder = store.objects.directory(for: review)
        if store.objects.contains(base, in: folder) { repository.objectDirectories = [folder.path] }
      }
      // Files with line comments load in full, even generated ones, so a comment there keeps its lines.
      repository.shownGeneratedPaths = Set(threads.compactMap { $0.comment.scope == .line ? $0.comment.path : nil })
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
      replies: thread.replies.map { ReplyReport(author: $0.author.rawValue, body: $0.body) },
      latestFrom: (thread.replies.last?.author ?? comment.author).rawValue)
    if comment.scope == .file, let path = comment.path, let file = document?.files.first(where: { $0.path == path }) {
      report.file = Self.describe(file)
    }
    guard comment.scope == .line else { return report }
    let (now, context) = place(comment)
    report.codeNow = now
    report.diffContext = context
    return report
  }

  /// What a file is, when the diff does not show it as text: for now, a file stored in Git LFS, whose pointer
  /// text would tell the agent nothing.
  static func describe(_ file: DiffFile) -> String? {
    guard case let .lfs(old, new) = file.content else { return nil }
    let bytes = { (count: Int) in ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file) }
    let kind = file.imageFormat.map { "A \($0.rawValue.uppercased()) image" } ?? "A file"
    var text = "\(kind) stored in Git LFS"
    if let new { text += ", \(bytes(new.size)) (sha256 \(new.shortOID))" } else { text += ", deleted" }
    if let old, old != new { text += ", was \(bytes(old.size)) (sha256 \(old.shortOID))" }
    if old == nil { text += ", added" }
    return text + "."
  }

  /// Where a line comment's code is now, and the diff around it.
  private func place(_ comment: Comment) -> (CodeNow, [DiffLine]?) {
    guard let document, let path = comment.path, let side = comment.side, let lines = comment.lines,
      let version = comment.fileVersion.flatMap(ObjectID.init(validating:))
    else { return (CodeNow(status: "unknown", lines: nil), nil) }
    guard let stored = storedVersions[version] else { return (CodeNow(status: "unknown", lines: nil), nil) }
    // The comment's file, following a rename, as the app does.
    let fileIndex = document.fileIndex(following: path, side: side.diffSide)
    let current = fileIndex.flatMap { text(of: document.files[$0], side: side.diffSide) }
    var anchor = Reanchoring.Context(original: stored, current: current)
      .anchor(lines: lines, elsewhere: side == .new ? elsewhere : [], path: fileIndex.map { document.files[$0].path })
    var placedIn = fileIndex
    if anchor.status != .outdated, anchor.path == nil, let fileIndex, document.files[fileIndex].path != path {
      anchor.path = document.files[fileIndex].path
    }
    if let moved = anchor.path { placedIn = document.files.firstIndex { $0.path == moved } }
    let status =
      switch anchor.status {
      case .current: "unchanged"
      case .moved: "moved"
      case .changed: "changed"
      case .outdated: current == nil ? "file_gone" : "outdated"
      }
    guard let span = anchor.lines, let placedIn else { return (CodeNow(status: status, lines: nil), nil) }
    return (
      CodeNow(status: status, lines: LineSpan(span), path: anchor.path),
      diff(around: span, side: side.diffSide, in: document, file: placedIn)
    )
  }

  /// The new side of every changed text file, with its base, for rule 5. Loaded only when a comment needs it.
  func otherFiles() -> [Reanchoring.OtherFile] {
    guard let document else { return [] }
    return document.files.compactMap { file in
      guard case .text = file.content, let new = file.new, new.blob != file.old?.blob,
        let current = text(of: file, side: .new)
      else { return nil }
      return Reanchoring.OtherFile(path: new.path, current: current, base: text(of: file, side: .old))
    }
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
    let cache = ContentCache()
    if let document {
      // Each commented file, following a rename.
      var indices = Set<Int>()
      for thread in threads where thread.comment.scope == .line {
        guard let path = thread.comment.path, let side = thread.comment.side else { continue }
        if let index = document.fileIndex(following: path, side: side.diffSide) { indices.insert(index) }
      }
      await loadSides(of: indices, cache: cache)
    }
    let folder = store.objects.directory(for: review)
    for thread in threads {
      guard let version = thread.comment.fileVersion.flatMap(ObjectID.init(validating:)), storedVersions[version] == nil,
        let bytes = try? store.objects.readBlob(version, from: folder)
      else { continue }
      storedVersions[version] = FileContent(id: version, decoding: bytes)
    }
    // Rule 5 searches the other changed files, so they are loaded only if a comment may have moved to one.
    if let document, threads.contains(where: mightHaveMovedElsewhere) {
      let changed = document.files.indices.filter { index in
        let file = document.files[index]
        guard case .text = file.content, let new = file.new else { return false }
        return new.blob != file.old?.blob
      }
      await loadSides(of: Set(changed), cache: cache)
      elsewhere = otherFiles()
    }
  }

  /// Loads both sides of these files of the document.
  private mutating func loadSides(of indices: Set<Int>, cache: ContentCache) async {
    guard let git, let repository, let document else { return }
    for index in indices.sorted() {
      let file = document.files[index]
      for side in DiffSide.allCases where file.side(side)?.blob != nil {
        guard let blob = file.side(side)?.blob, contents[blob] == nil else { continue }
        let request = ContentRequest(comparison: document.comparison, file: file, side: side)
        if let content = try? await git.content(request, in: repository, cache: cache) {
          contents[content.id] = content
        }
      }
    }
  }

  /// Whether a new-side line comment is outdated in its own file, with a block that rule 5 could follow.
  private func mightHaveMovedElsewhere(_ thread: ReviewThread) -> Bool {
    let comment = thread.comment
    guard let document, comment.scope == .line, comment.side == .new, let path = comment.path, let lines = comment.lines,
      let stored = comment.fileVersion.flatMap(ObjectID.init(validating:)).flatMap({ storedVersions[$0] })
    else { return false }
    let current = document.fileIndex(following: path, side: .new).flatMap { text(of: document.files[$0], side: .new) }
    let context = Reanchoring.Context(original: stored, current: current)
    return context.anchor(lines: lines).status == .outdated && context.mightHaveMovedElsewhere(lines: lines)
  }
}

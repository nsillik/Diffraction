import Foundation
import Git
import Observation
import ReviewUI

/// An open window, as Go to Window lists it.
struct WindowEntry: Identifiable, Equatable {
  /// What a row shows and a query matches. A query that matches several equally well matches the first.
  enum Part: CaseIterable {
    case folder
    case branch
    case session
    case repository
    case comparison
    case state
  }

  enum ReviewState: Equatable {
    case openThreads(Int)
    case waitingForAgent
    case approved

    var title: String {
      switch self {
      case let .openThreads(count): count == 1 ? "1 open thread" : "\(count) open threads"
      case .waitingForAgent: "Waiting for the agent"
      case .approved: "Approved"
      }
    }

    var symbol: String {
      switch self {
      case .openThreads: "text.bubble"
      case .waitingForAgent: "hourglass"
      case .approved: "checkmark.circle"
      }
    }
  }

  let id: ObjectIdentifier
  /// The worktree folder's name.
  var folder: String
  /// The repository the worktree belongs to. Nil when it has the folder's name, as in a main checkout.
  var repository: String?
  var branch: String?
  var comparison: String
  var state: ReviewState?
  /// The review's agent session, if it has one.
  var session: String?

  subscript(part: Part) -> String? {
    switch part {
    case .folder: folder
    case .branch: branch
    case .session: session
    case .repository: repository
    case .comparison: comparison
    case .state: state?.title
    }
  }

  /// The row as VoiceOver reads it.
  var accessibilityLabel: String {
    [
      folder, repository.map { "repository \($0)" }, branch.map { "branch \($0)" }, comparison, state?.title,
      session.map { "session \($0)" },
    ]
    .compactMap(\.self).joined(separator: ", ")
  }
}

extension WindowEntry {
  init(id: ObjectIdentifier, model: ComparisonWindowModel) {
    self.id = id
    folder = model.title
    repository = model.repository.map(Self.repositoryName).flatMap { [folder] in $0 == folder ? nil : $0 }
    branch = model.head?.displayName
    comparison =
      switch model.comparison {
      case .workingTree:
        model.repository?.pinnedBase.map { "Working Tree against the review's base (\($0.short))" }
          ?? "Working Tree against HEAD"
      default: model.comparison.title
      }
    guard let review = model.review else { return }
    state = Self.state(of: review)
    session = (review.session?.id).map(review.displayName(forSession:))
  }

  /// The name of the folder that holds `.git`, or a hidden bare repository such as `.bare`, or of any other bare
  /// repository or submodule without a `.git` suffix. It is the same for every worktree of the repository.
  static func repositoryName(_ repository: Repository) -> String {
    let common = repository.commonDirectory as NSString
    let name = common.lastPathComponent
    if name.hasPrefix(".") { return (common.deletingLastPathComponent as NSString).lastPathComponent }
    return name.hasSuffix(".git") ? String(name.dropLast(4)) : name
  }

  /// An approval's own notes are open threads, so an approval comes first. A thread the agent has is open too,
  /// so waiting comes before the open threads.
  static func state(of review: WindowReviewModel) -> ReviewState? {
    if ReviewInspector.approvedRound(in: review.roundSummaries, threads: review.threads) != nil { return .approved }
    if review.isWaitingForAgent { return .waitingForAgent }
    let open = review.threads.count { $0.comment.status == .open }
    return open > 0 ? .openThreads(open) : nil
  }
}

/// Go to Window's search and selection (see docs/ux.md, "Go to Window").
@Observable
final class GoToWindowModel {
  struct Row: Identifiable, Equatable {
    var entry: WindowEntry
    /// The matched characters' offsets in each part.
    var matches: [WindowEntry.Part: Set<Int>] = [:]
    var id: ObjectIdentifier { entry.id }
  }

  var query = "" {
    didSet { if query != oldValue { movedToID = nil } }
  }
  /// The row Return chooses: the one the user moved to, while it is listed, or else the default for the rows now,
  /// which change as branches and session names are read.
  var selectedID: ObjectIdentifier? {
    movedToID != nil && rows.contains { $0.id == movedToID } ? movedToID : defaultSelection
  }
  /// The row the arrow keys last moved to, since the query changed.
  private var movedToID: ObjectIdentifier?
  /// The open windows, most recently used first. Read again as they change, so a row's review stays current.
  private let entries: () -> [WindowEntry]
  /// The window the panel opened over, which a switch leaves.
  private let currentID: ObjectIdentifier?
  private let chosen: (ObjectIdentifier) -> Void

  init(
    currentID: ObjectIdentifier?, entries: @escaping () -> [WindowEntry], chosen: @escaping (ObjectIdentifier) -> Void
  ) {
    self.currentID = currentID
    self.entries = entries
    self.chosen = chosen
  }

  var rows: [Row] { Self.rows(entries(), matching: query) }

  /// The best match, or with no query, the window used before the current one, so Return goes back to it.
  private var defaultSelection: ObjectIdentifier? {
    let rows = rows
    guard query.allSatisfy(\.isWhitespace) else { return rows.first?.id }
    return (rows.first { $0.id != currentID } ?? rows.first)?.id
  }

  /// Every word of the query must match some part of a window. The best matches come first, and equal ones keep
  /// their order.
  static func rows(_ entries: [WindowEntry], matching query: String) -> [Row] {
    let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return entries.map { Row(entry: $0) } }
    var scored: [(row: Row, score: Int)] = []
    entries: for entry in entries {
      var row = Row(entry: entry)
      var total = 0
      for word in words {
        var best: (part: WindowEntry.Part, match: FuzzyMatch)?
        for part in WindowEntry.Part.allCases {
          guard let text = entry[part], let match = FuzzyMatch(word, in: text) else { continue }
          if match.score > best?.match.score ?? .min { best = (part, match) }
        }
        guard let best else { continue entries }
        total += best.match.score
        row.matches[best.part, default: []].formUnion(best.match.offsets)
      }
      scored.append((row, total))
    }
    return scored.enumerated()
      .sorted { ($1.element.score, $0.offset) < ($0.element.score, $1.offset) }
      .map(\.element.row)
  }

  /// Moves the selection, stopping at either end.
  func moveSelection(by step: Int) {
    let rows = rows
    guard !rows.isEmpty else { return }
    let selectedID = selectedID
    let index = rows.firstIndex { $0.id == selectedID }.map { $0 + step } ?? 0
    movedToID = rows[min(max(index, 0), rows.count - 1)].id
  }

  func returnPressed() {
    if let selectedID { chosen(selectedID) }
  }

  func rowClicked(_ id: ObjectIdentifier) {
    chosen(id)
  }
}

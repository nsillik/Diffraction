import Foundation

/// One commit of a range, as the sidebar lists it for stepping through.
public struct CommitSummary: Hashable, Sendable, Identifiable {
  public var id: ObjectID
  public var subject: String
  public var author: String
  public var date: Date
  /// Whether it has more than one parent. A merge's own diff is against its first parent.
  public var isMerge: Bool

  public init(id: ObjectID, subject: String, author: String, date: Date, isMerge: Bool = false) {
    self.id = id
    self.subject = subject
    self.author = author
    self.date = date
    self.isMerge = isMerge
  }
}

extension Git {
  /// At most this many of a range's commits are listed, newest kept, so a long branch stays cheap.
  public static let maximumListedCommits = 500

  /// The commits between a range's base and head, oldest first: what `base..head` names, in topological
  /// order. Empty unless both sides are commits and the comparison is a range. Writes nothing.
  public func commits(in comparison: ResolvedComparison, repository: Repository) async throws(GitError) -> [CommitSummary] {
    guard case let .revision(revision) = comparison.comparison, RevisionForm(revision) != .commit(revision),
      case let .commit(head) = comparison.head
    else { return [] }
    let base: ObjectID
    switch comparison.base {
    case let .commit(id), let .mergeBase(id, _, _): base = id
    case .emptyTree: return []
    }
    // Unit separators between fields and NUL between commits, which subjects cannot contain.
    let output = try await self.output(
      [
        "-c", "log.showSignature=false", "log", "--topo-order", "--no-color", "-z",
        "--max-count=\(Git.maximumListedCommits)", Git.commitFormat,
        "\(base.rawValue)..\(head.rawValue)", "--",
      ], in: repository)
    return Git.commitSummaries(output).reversed()
  }

  /// The fields ``commitSummaries(_:)`` reads.
  static let commitFormat = "--format=%H%x1f%P%x1f%at%x1f%an%x1f%s"

  /// Parses `git log -z` output in ``commitFormat``, in its order.
  static func commitSummaries(_ output: Data) -> [CommitSummary] {
    Git.nullSeparated(output).compactMap { record -> CommitSummary? in
      let fields = record.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
      guard fields.count == 5, let id = ObjectID(validating: fields[0]) else { return nil }
      return CommitSummary(
        id: id, subject: fields[4], author: fields[3],
        date: Date(timeIntervalSince1970: TimeInterval(fields[2]) ?? 0),
        isMerge: fields[1].split(separator: " ").count > 1)
    }
  }
}

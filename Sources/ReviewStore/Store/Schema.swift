import Foundation
import Git
import SQLiteData

// The review store's tables (see docs/agentic-features.md, "Review model" and "Storage").
//
// Ids are integers that never repeat, because agents and people name them as `r3` and `c12`. A prompt
// copied an hour ago must never point at a different review whose id was reused.

/// A review: the comments on one comparison in one worktree, against a pinned base.
@Table public struct Review: Identifiable, Hashable, Sendable {
  public let id: ReviewID
  /// Names the review's folder of git objects. Derived from the common directory when the review starts,
  /// then kept, so the folder stays put if the repository is later relinked.
  public var repositoryKey: String
  /// The git directory shared by all worktrees of the repository. Reviews are keyed by it.
  public var commonDirectory: String
  /// The top level of the worktree the review was started in.
  public var worktree: String
  /// What the user asked to compare, as ``Comparison/storageKey`` spells it.
  public var comparison: String
  /// The base the review pinned when it started. Every round compares against it.
  public var base: String
  public var objectFormat: ObjectFormat
  public var createdAt: Date
  /// When the review was closed. A closed review is no longer the draft for its comparison.
  public var closedAt: Date?
  /// The agent session sends go to, by its id in ``AgentSession``. Nil with a user tie means "copy the prompt".
  public var agentSession: String?
  /// Why the review is tied to ``agentSession``, or nil if it is not tied.
  public var agentTie: AgentTie?
  /// Whether the review's window last showed "Changes Since My Review", so the next window for it opens
  /// there (issue #56).
  public var showsChangesSince: Bool = false

  public init(
    id: ReviewID, repositoryKey: String, commonDirectory: String, worktree: String, comparison: String,
    base: String, objectFormat: ObjectFormat, createdAt: Date, closedAt: Date? = nil, agentSession: String? = nil,
    agentTie: AgentTie? = nil, showsChangesSince: Bool = false
  ) {
    self.id = id
    self.repositoryKey = repositoryKey
    self.commonDirectory = commonDirectory
    self.worktree = worktree
    self.comparison = comparison
    self.base = base
    self.objectFormat = objectFormat
    self.createdAt = createdAt
    self.closedAt = closedAt
    self.agentSession = agentSession
    self.agentTie = agentTie
    self.showsChangesSince = showsChangesSince
  }
}

/// One "Send to agent". Sending closes a round: the review's draft comments join it.
///
/// A round records when it was sent, HEAD, how it was delivered, and a snapshot of the diff the user last saw
/// (see docs/agentic-features.md, "Changes since my review").
@Table public struct Round: Identifiable, Hashable, Sendable {
  public let id: RoundID
  public var reviewID: ReviewID
  /// 1 for the first send of a review, then 2, and so on.
  public var number: Int
  public var sentAt: Date
  /// HEAD when the round was sent, since the agent may commit. Nil for an unborn HEAD.
  public var headCommit: String?
  /// The tree of the diff the user last saw when sending: the base with each new side as shown. Nil for
  /// rounds sent before milestone 3, and when the snapshot could not be written (see ``snapshotProblem``).
  public var snapshotTree: String?
  /// When an agent first read the review after this round was sent.
  public var pickedUpAt: Date?
  /// The agent session that picked the round up, from `CLAUDE_CODE_SESSION_ID`.
  public var pickedUpBy: String?
  /// How the prompt reached the agent, once the send has delivered it.
  public var delivery: Delivery?
  /// The session the prompt was pushed to.
  public var deliveredTo: String?
  /// Whether the agent's session was working when the round was sent, if Diffraction could tell.
  public var agentBusy: Bool?
  /// Paths on screen whose content the snapshot does not hold, such as a binary file that changed between
  /// display and Send, or a collapsed untracked directory.
  @Column(as: PathList.self)
  public var contentNotKept: [String] = []
  /// Paths that changed after the diff on screen was computed, and before the round was sent. Their later
  /// state appears under "changes since".
  @Column(as: PathList.self)
  public var changedAfterViewing: [String] = []
  /// Whether other files may also have changed after the diff was computed, because the file watcher asked
  /// for a rescan, as after events were dropped, so it could not list them.
  public var changedAfterViewingUnknown: Bool = false
  /// Why the snapshot could not be written, if it could not. The round is sent anyway.
  public var snapshotProblem: String?
  /// Whether the user approved the changes with this round, rather than asking for more (see
  /// docs/agentic-features.md, "Approving").
  public var approved: Bool = false
  /// Whether the user marked the code reviewed with this round, a checkpoint: nothing was sent, no comment
  /// joined it, and the changes since are compared with it (issue #63).
  public var checkpoint: Bool = false
  /// For a checkpoint, a fingerprint of the review's comments and replies when it was made, as
  /// ``ReviewThread/state(of:)`` gives it. Undo is allowed only while they are unchanged.
  public var checkpointState: String?
  /// The review's base when the round closed, which its snapshot was built on. Nil for rounds before
  /// migration 10 whose review's base has not moved since, so it is the review's base (issue #60).
  public var base: String?
  /// The resolved new side of a revision approval, independent of checkout HEAD. Nil before migration 13.
  public var approvedCommit: String?

  public init(
    id: RoundID, reviewID: ReviewID, number: Int, sentAt: Date, headCommit: String? = nil,
    snapshotTree: String? = nil, pickedUpAt: Date? = nil, pickedUpBy: String? = nil, delivery: Delivery? = nil,
    deliveredTo: String? = nil, agentBusy: Bool? = nil, contentNotKept: [String] = [],
    changedAfterViewing: [String] = [], changedAfterViewingUnknown: Bool = false, snapshotProblem: String? = nil,
    approved: Bool = false, checkpoint: Bool = false, checkpointState: String? = nil, base: String? = nil,
    approvedCommit: String? = nil
  ) {
    self.id = id
    self.reviewID = reviewID
    self.number = number
    self.sentAt = sentAt
    self.headCommit = headCommit
    self.snapshotTree = snapshotTree
    self.pickedUpAt = pickedUpAt
    self.pickedUpBy = pickedUpBy
    self.delivery = delivery
    self.deliveredTo = deliveredTo
    self.agentBusy = agentBusy
    self.contentNotKept = contentNotKept
    self.changedAfterViewing = changedAfterViewing
    self.changedAfterViewingUnknown = changedAfterViewingUnknown
    self.snapshotProblem = snapshotProblem
    self.approved = approved
    self.checkpoint = checkpoint
    self.checkpointState = checkpointState
    self.base = base
    self.approvedCommit = approvedCommit
  }
}

extension [Round] {
  /// The latest round the agent was sent, leaving out checkpoints, which tell it nothing.
  public var latestSent: Round? { last { !$0.checkpoint } }
}

/// An agent session that Diffraction has heard from: through the CLI handoff, or when it read a review.
///
/// The agent, socket, and configuration folder are what the session reported about itself, so a push can reach
/// it even when the agent's own records are missing.
@Table public struct AgentSession: Identifiable, Hashable, Sendable {
  /// The session's UUID: `CLAUDE_CODE_SESSION_ID`, or Codex's thread id.
  public let id: String
  /// Claude Code's inbox socket, from `CLAUDE_CODE_MESSAGING_SOCKET`.
  public var socketPath: String?
  /// The agent's configuration folder, from `CLAUDE_CONFIG_DIR` or `CODEX_HOME`, when the session set one.
  public var configDirectory: String?
  /// When Diffraction last heard from the session.
  public var seenAt: Date
  /// The agent the session runs. Sessions recorded before migration 12 are Claude Code's.
  public var agent: AgentKind = .claudeCode

  public init(
    id: String, socketPath: String? = nil, configDirectory: String? = nil, seenAt: Date,
    agent: AgentKind = .claudeCode
  ) {
    self.id = id
    self.socketPath = socketPath
    self.configDirectory = configDirectory
    self.seenAt = seenAt
    self.agent = agent
  }

  public init(_ environment: SessionEnvironment, seenAt: Date) {
    self.init(
      id: environment.id, socketPath: environment.socketPath, configDirectory: environment.configDirectory,
      seenAt: seenAt, agent: environment.agent)
  }

  public var environment: SessionEnvironment {
    SessionEnvironment(agent: agent, id: id, socketPath: socketPath, configDirectory: configDirectory)
  }
}

extension AgentKind: QueryBindable {}

/// A thread's first comment. Its id names the whole thread.
@Table public struct Comment: Identifiable, Hashable, Sendable {
  public let id: CommentID
  public var reviewID: ReviewID
  /// The round the comment was sent in. Agent comments are visible immediately and never belong to a user round.
  public var roundID: RoundID?
  public var scope: CommentScope
  /// The file's display path, for line and file comments.
  public var path: String?
  /// The side a line comment anchors to.
  public var side: CommentSide?
  /// The first and last line of a line comment, 1-based and inclusive, in ``fileVersion``.
  public var startLine: Int?
  public var endLine: Int?
  /// The commented lines as they read when the comment was written, joined with newlines.
  public var quotedLines: String?
  /// The blob id of the whole file the comment was written against, kept in the review's object folder.
  public var fileVersion: String?
  /// Markdown.
  public var body: String
  public var status: CommentStatus
  public var author: Author
  /// The agent session that wrote the comment, if an agent did.
  public var authorSession: String?
  public var createdAt: Date
  /// When the text was last edited. A status change does not count.
  public var updatedAt: Date
  /// Whether the user replied in, reopened, or edited the sent thread after its latest round. The next round sends
  /// that follow-up and clears this, as it takes drafts (issue #46).
  public var hasUnsentFollowUp = false
  /// When the status last changed. Nil if it never has, or last did before migration 11.
  public var statusChangedAt: Date?

  public init(
    id: CommentID, reviewID: ReviewID, roundID: RoundID? = nil, scope: CommentScope, path: String? = nil,
    side: CommentSide? = nil, startLine: Int? = nil, endLine: Int? = nil, quotedLines: String? = nil,
    fileVersion: String? = nil, body: String, status: CommentStatus = .open, author: Author = .user,
    authorSession: String? = nil, createdAt: Date, updatedAt: Date, hasUnsentFollowUp: Bool = false,
    statusChangedAt: Date? = nil
  ) {
    self.id = id
    self.reviewID = reviewID
    self.roundID = roundID
    self.scope = scope
    self.path = path
    self.side = side
    self.startLine = startLine
    self.endLine = endLine
    self.quotedLines = quotedLines
    self.fileVersion = fileVersion
    self.body = body
    self.status = status
    self.author = author
    self.authorSession = authorSession
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.hasUnsentFollowUp = hasUnsentFollowUp
    self.statusChangedAt = statusChangedAt
  }

  /// Whether the comment is still a draft, which only the user sees.
  public var isDraft: Bool { author == .user && roundID == nil }

  /// The commented lines, for line comments.
  public var lines: ClosedRange<Int>? {
    guard let startLine, let endLine, startLine <= endLine else { return nil }
    return startLine...endLine
  }
}

/// A later message in a thread, from the user or an agent.
@Table public struct Reply: Identifiable, Hashable, Sendable {
  public let id: ReplyID
  public var commentID: CommentID
  /// Markdown.
  public var body: String
  public var author: Author
  public var authorSession: String?
  public var createdAt: Date

  public init(
    id: ReplyID, commentID: CommentID, body: String, author: Author, authorSession: String? = nil,
    createdAt: Date
  ) {
    self.id = id
    self.commentID = commentID
    self.body = body
    self.author = author
    self.authorSession = authorSession
    self.createdAt = createdAt
  }
}

// Drafts cross into the database's queue. Their fields are all Sendable.
extension Comment.Draft: Sendable {}

// MARK: - Ids

/// A review's id, shown as `r3`.
public struct ReviewID: Hashable, Sendable, Comparable, QueryBindable, RawRepresentable, CustomStringConvertible {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
  public init(_ rawValue: Int64) { self.rawValue = rawValue }

  /// Parses `r3`, `R3`, or `3`.
  public init?(text: some StringProtocol) {
    guard let value = parsePrefixedID(text, prefix: "r") else { return nil }
    self.rawValue = value
  }

  public var description: String { "r\(rawValue)" }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A comment's id, shown as `c12`. It also names the comment's thread.
public struct CommentID: Hashable, Sendable, Comparable, QueryBindable, RawRepresentable, CustomStringConvertible {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
  public init(_ rawValue: Int64) { self.rawValue = rawValue }

  /// Parses `c12`, `C12`, or `12`.
  public init?(text: some StringProtocol) {
    guard let value = parsePrefixedID(text, prefix: "c") else { return nil }
    self.rawValue = value
  }

  public var description: String { "c\(rawValue)" }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct RoundID: Hashable, Sendable, QueryBindable, RawRepresentable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
  public init(_ rawValue: Int64) { self.rawValue = rawValue }
}

public struct ReplyID: Hashable, Sendable, Comparable, QueryBindable, RawRepresentable {
  public var rawValue: Int64
  public init(rawValue: Int64) { self.rawValue = rawValue }
  public init(_ rawValue: Int64) { self.rawValue = rawValue }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Accepts an optional one-letter prefix in either case, then 1 to 18 digits.
private func parsePrefixedID(_ text: some StringProtocol, prefix: Character) -> Int64? {
  var digits = Substring(text.trimmingCharacters(in: .whitespaces))
  if let first = digits.first, first.lowercased() == String(prefix) { digits = digits.dropFirst() }
  guard (1...18).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }),
    let value = Int64(digits), value > 0
  else { return nil }
  return value
}

// MARK: - Values

/// What a comment is about.
public enum CommentScope: String, Hashable, Sendable, QueryBindable, CaseIterable {
  /// One line or a range of lines on one side of a file.
  case line
  /// A whole file.
  case file
  /// The whole review.
  case review
}

/// The side of the diff a line comment anchors to.
public enum CommentSide: String, Hashable, Sendable, QueryBindable, CaseIterable {
  /// The base the review compares against.
  case old
  /// The current code.
  case new

  public init(_ side: DiffSide) {
    self = side == .old ? .old : .new
  }

  public var diffSide: DiffSide { self == .old ? .old : .new }
}

/// Where a thread stands. Agents mark threads addressed. Only the user resolves them.
public enum CommentStatus: String, Hashable, Sendable, QueryBindable, CaseIterable {
  case open
  case addressed
  case resolved
}

/// Who wrote a comment or reply.
public enum Author: String, Hashable, Sendable, QueryBindable, CaseIterable {
  case user
  case agent
}

/// Why a review is tied to an agent session (see docs/agentic-features.md, "Choosing the session").
public enum AgentTie: String, Hashable, Sendable, QueryBindable, CaseIterable {
  /// The session ran `diffraction` to open the window.
  case launch
  /// The session was the first to read the review.
  case reader
  /// The user chose the session, or chose to copy the prompt.
  case user
}

/// How a round's prompt reached the agent.
public enum Delivery: String, Hashable, Sendable, QueryBindable, CaseIterable {
  /// Written to the session's inbox socket.
  case pushed
  /// Put on the clipboard for the user to paste.
  case copied
}

/// The hash a repository uses for object ids.
public enum ObjectFormat: String, Hashable, Sendable, QueryBindable, CaseIterable {
  case sha1
  case sha256

  /// The format of an id, by its length.
  public init(of id: ObjectID) {
    self = id.rawValue.utf8.count == 64 ? .sha256 : .sha1
  }
}

// MARK: - Comparisons

extension Comparison {
  /// How a review stores its comparison: `worktree`, `staged`, `rev:<revision>`, or `pr:<number>`.
  public var storageKey: String {
    switch self {
    case .workingTree: "worktree"
    case .staged: "staged"
    case let .revision(revision): "rev:\(revision)"
    case let .pullRequest(number): "pr:\(number)"
    }
  }

  public init?(storageKey: String) {
    switch storageKey {
    case "worktree": self = .workingTree
    case "staged": self = .staged
    case _ where storageKey.hasPrefix("rev:") && storageKey.count > 4:
      self = .revision(String(storageKey.dropFirst(4)))
    case _ where storageKey.hasPrefix("pr:"):
      guard let number = Int(storageKey.dropFirst(3)), number > 0 else { return nil }
      self = .pullRequest(number)
    default: return nil
    }
  }
}

extension Review {
  /// The comparison, or nil if a newer version of Diffraction stored a kind this one does not know.
  public var parsedComparison: Comparison? { Comparison(storageKey: comparison) }
}

import Foundation
import Git

/// The prompt "Send to agent" delivers, by clipboard in milestone 2 and by live push in milestone 3 (see
/// docs/agentic-features.md, "The prompt").
///
/// The first sentence counters Claude Code's framing of a pushed message as coming from another session. Codex
/// shows a queued message as the user's own, so a prompt pushed to Codex leaves that sentence out (issue #87).
/// A copied prompt keeps it, since the agent it is pasted into is not known.
/// The prompt names the MCP tools first and the CLI second, and stays a pointer to the review.
public enum AgentPrompt {
  /// The first paragraph's opening, for the agent the prompt is pushed to, or nil when it is copied.
  static func opening(for agent: AgentKind?) -> String {
    let opening = "This is the user's code review from Diffraction, their diff review app."
    return agent == .codex ? opening : opening + " It is not from another Claude session."
  }

  /// `checkpoint` is the round the user marked the code reviewed in since the last send, if any (issue #63).
  /// `agent` is the agent the prompt is pushed to, or nil when it is copied.
  public static func text(
    review: ReviewID, openComments: Int, checkpoint: Int? = nil, agent: AgentKind? = nil
  ) -> String {
    let comments = openComments == 1 ? "1 open comment" : "\(openComments) open comments"
    let reviewed = checkpoint.map {
      "\n\nThe user had already reviewed the code as it was at round \($0), and marked it reviewed without sending anything, so new comments are about what changed after it."
    } ?? ""
    return """
      \(opening(for: agent))\(reviewed)

      Review \(review) has \(comments) on your changes in this worktree. Read it with the diffraction MCP tool show_review (review_id "\(review)"). For each open comment, make the change it asks for, then call reply with the comment id, a one-line summary, and addressed: true. If you disagree or need an answer, reply with addressed: false and leave the code as it is.

      If the diffraction tools are not available, use the CLI: `diffraction review show \(review)`, then `diffraction reply <comment-id> --addressed "<summary>"`.
      """
  }

  /// What Approve tells the agent: the user approved its changes and asks for nothing more (issue #37). Notes
  /// written with the approval are the comments to act on.
  ///
  /// Send Again uses the saved endpoint even if the revision has moved since approval.
  public static func approval(
    round: Round, comparison: Comparison, notes: [CommentID], agent: AgentKind? = nil
  ) -> String {
    let review = round.reviewID
    let changes: String
    switch comparison {
    case .workingTree:
      let through = round.headCommit.map { "your changes up to commit \($0.prefix(12)) and " } ?? ""
      changes = through + "the uncommitted changes in this worktree"
    case .staged:
      changes = "only the staged changes in this worktree"
    case .revision, .pullRequest:
      // Older approvals have no endpoint. Checkout HEAD may be unrelated to the reviewed range.
      changes = round.approvedCommit.map { "your changes up to commit \($0.prefix(12))" }
        ?? "the changes in this comparison"
    }
    let note: String
    switch notes.count {
    case 0:
      note = " There is nothing to do for this review."
    case 1:
      note =
        " They left one note, \(notes[0]). Read it with the diffraction MCP tool show_thread (comment_id \"\(notes[0])\"), do what it says, then reply to it with addressed: true. If the tools are not available, use `diffraction thread show \(notes[0])`."
    default:
      let names = notes.map(\.description)
      note =
        " They left notes, \(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1]). Read them with the diffraction MCP tool show_review (review_id \"\(review)\"), do what they say, then reply to each with addressed: true. If the tools are not available, use `diffraction review show \(review)`."
    }
    return """
      \(opening(for: agent))

      The user reviewed \(changes), and approved them in review \(review), with no further changes requested.\(note)
      """
  }

  /// The latest checkpoint after the last round sent before `round`, or before every round if `round` is nil:
  /// the one a send's prompt mentions. A send since then already mentioned it.
  public static func checkpoint(before round: Round?, in rounds: [Round]) -> Int? {
    let limit = round?.number ?? Int.max
    let earlier = rounds.filter { $0.number < limit }.sorted { $0.number < $1.number }
    let sinceLastSent = earlier.reversed().prefix { $0.checkpoint }
    return sinceLastSent.first?.number
  }
}

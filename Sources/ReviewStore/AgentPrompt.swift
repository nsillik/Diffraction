import Foundation

/// The prompt "Send to agent" delivers, by clipboard in milestone 2 and by live push in milestone 3 (see
/// docs/agentic-features.md, "The prompt").
///
/// The first sentence counters Claude Code's framing of a pushed message as coming from another session.
/// The prompt names the MCP tools first and the CLI second, and stays a pointer to the review.
public enum AgentPrompt {
  public static func text(review: ReviewID, openComments: Int) -> String {
    let comments = openComments == 1 ? "1 open comment" : "\(openComments) open comments"
    return """
      This is the user's code review from Diffraction, their diff review app. It is not from another Claude session.

      Review \(review) has \(comments) on your changes in this worktree. Read it with the diffraction MCP tool show_review (review_id "\(review)"). For each open comment, make the change it asks for, then call reply with the comment id, a one-line summary, and addressed: true. If you disagree or need an answer, reply with addressed: false and leave the code as it is.

      If the diffraction tools are not available, use the CLI: `diffraction review show \(review)`, then `diffraction reply <comment-id> --addressed "<summary>"`.
      """
  }

  /// What Approve tells the agent: the user approved its changes and asks for nothing more (issue #37). Notes
  /// written with the approval are the comments to act on.
  ///
  /// `headCommit` is HEAD when the user approved. `includesUncommitted` says the review covered the working
  /// tree or the index, beyond that commit.
  public static func approval(
    review: ReviewID, headCommit: String?, includesUncommitted: Bool, notes: [CommentID]
  ) -> String {
    let commit = headCommit.map { "commit \(String($0.prefix(12)))" }
    let scope: String =
      switch (commit, includesUncommitted) {
      case let (commit?, true): "up to \(commit) and the uncommitted changes in this worktree"
      case let (commit?, false): "up to \(commit)"
      case (nil, _): "in this worktree"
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
      This is the user's code review from Diffraction, their diff review app. It is not from another Claude session.

      The user reviewed your changes \(scope), and approved them in review \(review), with no further changes requested.\(note)
      """
  }
}

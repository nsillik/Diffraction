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
}

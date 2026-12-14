import Foundation
import ReviewStore

/// The MCP tools for reading reviews, starting threads and replying (see docs/agentic-features.md,
/// "Agent interface"). Claude Code shows them as `mcp__diffraction__<name>`.
public struct ReviewTools: ToolProvider {
  let reviews: AgentReviews

  public init(reviews: AgentReviews) {
    self.reviews = reviews
  }

  public static let instructions = """
    Diffraction is the user's code review app for your changes. When the user sends you a Diffraction \
    review, call show_review, make the change each open comment asks for, then call reply once per comment \
    (addressed=true when it is handled). Use create_comment to start a separate thread for the user. Only the user resolves threads.
    """

  /// Claude Code saves a result over 50,000 characters to a file unless the tool allows more.
  static let largeResults: JSON = ["anthropic/maxResultSizeChars": 200_000]

  static let commentID: JSON = ["type": "string", "pattern": "^[cC]?[0-9]+$"]

  public let tools: [ToolDefinition] = [
    ToolDefinition(
      name: "show_review", title: "Show Diffraction review",
      description: """
        Read a code review the user wrote in Diffraction about your changes in this repository. Returns every \
        comment thread: its id, the initial comment, the file, side, and line range, the quoted lines, the \
        surrounding diff, whether that code has changed since the comment, and earlier replies. Line comments \
        on side "new" refer to the current code; side "old" refers to the base the review compares against. \
        Without review_id, returns the newest review on this worktree that still has open comments. Reading a \
        review tells the user you picked it up. A checkpoint round means the user reviewed the code as it was \
        then and asked for nothing, so later comments are about what changed after it.
        """,
      inputSchema: [
        "type": "object",
        "properties": [
          "review_id": [
            "type": "string", "pattern": "^[rR]?[0-9]+$",
            "description": "Review id from the user's message, such as \"r12\".",
          ]
        ],
        "additionalProperties": false,
      ], readOnly: true, idempotent: true, meta: largeResults),
    ToolDefinition(
      name: "show_thread", title: "Show one Diffraction comment thread",
      description: """
        Read one comment thread from a Diffraction review, with its code context, current location, and all \
        replies. Use it when the user points you at a single comment, or to re-read a thread after the user \
        answered your reply.
        """,
      inputSchema: [
        "type": "object",
        "properties": ["comment_id": commentID.merging(["description": "Comment id such as \"c3\"."])],
        "required": ["comment_id"], "additionalProperties": false,
      ], readOnly: true, idempotent: true, meta: largeResults),
    ToolDefinition(
      name: "create_comment", title: "Start a Diffraction comment thread",
      description: """
        Leave a standalone Markdown comment for the user, without replying or sending a review. Use review_id \
        for an existing comparison. Otherwise start or join the current working-tree review. Omit path for a \
        review note, or supply a repository-relative diff path for a file comment. To select text, add a \
        1-based line and optional inclusive end_line. Use the destination path for renames. Returns both IDs.
        """,
      inputSchema: [
        "type": "object",
        "properties": [
          "review_id": ["type": "string", "pattern": "^[rR]?[0-9]+$"],
          "body": ["type": "string", "minLength": 1],
          "path": ["type": "string", "minLength": 1],
          "line": ["type": "integer", "minimum": 1],
          "end_line": ["type": "integer", "minimum": 1],
          "side": ["type": "string", "enum": ["old", "new"], "description": "Defaults to new for lines."],
        ],
        "required": ["body"], "additionalProperties": false,
      ], readOnly: false, idempotent: false),
    ToolDefinition(
      name: "reply", title: "Reply to a Diffraction comment",
      description: """
        Reply to one comment thread in a Diffraction review. Say briefly what you changed, or why you did not \
        change anything. Set addressed=true when the comment is handled. Leave it false to ask a question or \
        disagree; the user will answer in the thread. Markdown works. Returns the comments in the review that \
        are still open.
        """,
      inputSchema: [
        "type": "object",
        "properties": [
          "comment_id": commentID.merging(["description": "Comment id such as \"c3\"."]),
          "body": ["type": "string", "minLength": 1, "description": "The reply the user reads, in Markdown."],
          "addressed": [
            "type": "boolean", "default": false,
            "description": "True if the comment is handled. The user still decides whether to resolve it.",
          ],
        ],
        "required": ["comment_id", "body"], "additionalProperties": false,
      ], readOnly: false, idempotent: false),
    ToolDefinition(
      name: "mark_addressed", title: "Mark Diffraction comments addressed",
      description: """
        Mark one or more comments in a Diffraction review as addressed without writing a reply, for example \
        when one change handles several comments. Prefer reply with addressed=true when there is something \
        worth saying. Returns the comments that are still open.
        """,
      inputSchema: [
        "type": "object",
        "properties": [
          "comment_ids": [
            "type": "array", "items": commentID, "minItems": 1, "description": "Comment ids such as [\"c3\", \"c4\"].",
          ]
        ],
        "required": ["comment_ids"], "additionalProperties": false,
      ], readOnly: false, idempotent: true),
  ]

  public func call(_ name: String, arguments: [String: JSON]) async -> ToolResult {
    do {
      switch name {
      case "show_review":
        let id = try arguments["review_id"]?.string.map(Self.reviewID)
        return ToolResult(text: Render.review(try await reviews.showReview(id)))
      case "show_thread":
        let id = try Self.commentID(arguments["comment_id"])
        return ToolResult(text: Render.thread(try await reviews.showThread(id)))
      case "create_comment":
        guard arguments.keys.allSatisfy({ ["body", "review_id", "path", "line", "end_line", "side"].contains($0) }),
          let body = arguments["body"]?.string,
          ["review_id", "path", "side"].allSatisfy({ arguments[$0] == nil || arguments[$0]?.string != nil }),
          ["line", "end_line"].allSatisfy({ arguments[$0] == nil || arguments[$0]?.int != nil })
        else { throw AgentError.other("Invalid create_comment arguments. Check body, review_id, path, side and line numbers.") }
        let target = try CommentTarget(
          reviewID: arguments["review_id"]?.string.map(Self.reviewID), path: arguments["path"]?.string,
          line: arguments["line"]?.int.map(Int.init), endLine: arguments["end_line"]?.int.map(Int.init),
          side: arguments["side"]?.string)
        return ToolResult(text: try await reviews.createComment(target, body: body).message)
      case "reply":
        let id = try Self.commentID(arguments["comment_id"])
        guard let body = arguments["body"]?.string else { throw AgentError.emptyBody }
        let addressed = arguments["addressed"]?.bool ?? false
        let report = try await reviews.reply(to: id, body: body, addressed: addressed)
        return ToolResult(text: Render.write(report, verb: "Replied to"))
      case "mark_addressed":
        let ids = try (arguments["comment_ids"]?.array ?? []).map { try Self.commentID($0) }
        return ToolResult(text: Render.write(try await reviews.markAddressed(ids), verb: "Marked addressed:"))
      default:
        return ToolResult(text: "Unknown tool \(name).", isError: true)
      }
    } catch let error as AgentError {
      return ToolResult(text: error.errorDescription ?? "\(error)", isError: true)
    } catch {
      return ToolResult(text: error.localizedDescription, isError: true)
    }
  }

  static func reviewID(_ text: String) throws(AgentError) -> ReviewID {
    guard let id = ReviewID(text: text) else { throw .invalidReviewID(text) }
    return id
  }

  /// A comment id given as text, such as "c3", or as a number.
  static func commentID(_ value: JSON?) throws(AgentError) -> CommentID {
    switch value {
    case nil, .null?: throw .noCommentIDs
    case let .string(text)?:
      guard let id = CommentID(text: text) else { throw .invalidCommentID("\"\(text)\"") }
      return id
    case let .int(number)? where number > 0:
      return CommentID(number)
    case let other?:
      throw .invalidCommentID(String(decoding: other.encodedLine(), as: UTF8.self))
    }
  }
}

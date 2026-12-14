import Foundation
import ReviewStore

/// The CLI's review commands, which offer what the MCP tools offer (see docs/agentic-features.md, "Agent
/// interface").
public enum AgentCommand: Equatable, Sendable {
  case showReview(ReviewID?, json: Bool)
  case listReviews(all: Bool, json: Bool)
  case showThread(CommentID, json: Bool)
  /// `body` nil means read it from standard input.
  case comment(CommentTarget, body: String?, json: Bool)
  case reply(CommentID, body: String?, addressed: Bool)
  case addressed([CommentID])
  case mcp

  /// The words that start these commands.
  public static let words: Set<String> = ["review", "thread", "reply", "addressed", "comment", "mcp"]

  public static let usage = """
    Usage: diffraction review show [review-id] [--json]
           diffraction review list [--all] [--json]
           diffraction thread show <comment-id> [--json]
           diffraction comment [--review r2] [--file path [--line n [--end-line n] [--side old|new]]] [--json] <text>
           diffraction reply <comment-id> [--addressed] <text>
           diffraction addressed <comment-id>...
           diffraction mcp

    review show     Prints a review with every thread and its code. Without an id, the newest review with
                    open comments on this worktree. Reading a review tells the user it was picked up.
    review list     Lists reviews with open comments, or every review with --all.
    thread show     Prints one thread with its code and replies.
    comment         Starts an agent thread in the working tree or specified review. Use - to read stdin.
    reply           Replies to a thread. --addressed also marks it addressed. A text of - reads standard input.
    addressed       Marks comments addressed without a reply.
    mcp             Serves the same as MCP tools over standard input and output, for Claude Code.

    Ids look like r2 for a review and c3 for a comment. Exit status: 0 success, 1 an error, 2 bad usage.
    """

  /// Parses the words after `diffraction`.
  public static func parse(_ arguments: [String]) throws(AgentCommandError) -> AgentCommand {
    var words = arguments
    guard !words.isEmpty else { throw .usage("No command.") }
    let command = words.removeFirst()
    if command == "comment" { return try parseComment(words) }
    var json = false
    var all = false
    var addressed = false
    var rest: [String] = []
    var literal = false
    for word in words {
      if literal || !word.hasPrefix("--") {
        rest.append(word)
        continue
      }
      switch word {
      case "--": literal = true
      case "--json": json = true
      case "--all": all = true
      case "--addressed": addressed = true
      default: throw .usage("Unknown option \(word).")
      }
    }
    func noFlags(_ allowed: Set<String>) throws(AgentCommandError) {
      let used: [(String, Bool)] = [("--json", json), ("--all", all), ("--addressed", addressed)]
      if let flag = used.first(where: { $0.1 && !allowed.contains($0.0) }) {
        throw .usage("\(flag.0) does not apply to \(command).")
      }
    }
    switch command {
    case "review":
      guard let sub = rest.first else { throw .usage("review needs show or list.") }
      let ids = Array(rest.dropFirst())
      switch sub {
      case "show":
        try noFlags(["--json"])
        guard ids.count <= 1 else { throw .usage("review show takes at most one review id.") }
        return .showReview(try ids.first.map(reviewID), json: json)
      case "list":
        try noFlags(["--json", "--all"])
        guard ids.isEmpty else { throw .usage("review list takes no ids.") }
        return .listReviews(all: all, json: json)
      default:
        throw .usage("review needs show or list, not \(sub).")
      }
    case "thread":
      try noFlags(["--json"])
      guard rest.first == "show", rest.count == 2 else { throw .usage("Use: diffraction thread show <comment-id>.") }
      return .showThread(try commentID(rest[1]), json: json)
    case "reply":
      try noFlags(["--addressed"])
      guard rest.count >= 2 else { throw .usage("Use: diffraction reply <comment-id> [--addressed] <text>.") }
      let text = rest.dropFirst().joined(separator: " ")
      return .reply(try commentID(rest[0]), body: text == "-" ? nil : text, addressed: addressed)
    case "addressed":
      try noFlags([])
      guard !rest.isEmpty else { throw .usage("Use: diffraction addressed <comment-id>...") }
      return .addressed(try rest.map(commentID))
    case "mcp":
      try noFlags([])
      guard rest.isEmpty else { throw .usage("mcp takes no arguments.") }
      return .mcp
    default:
      throw .usage("Unknown command \(command).")
    }
  }

  private static func parseComment(_ words: [String]) throws(AgentCommandError) -> AgentCommand {
    var options: [String: String] = [:]
    var body: [String] = []
    var iterator = words.makeIterator()
    var json = false
    while let word = iterator.next() {
      if word == "--" {
        body.append(contentsOf: iterator)
        break
      }
      if word == "--json" { json = true; continue }
      if !word.hasPrefix("--") { body.append(word); continue }
      guard ["--review", "--file", "--line", "--end-line", "--side"].contains(word),
        options[word] == nil, let value = iterator.next(), !value.hasPrefix("--")
      else { throw .usage("Unknown, repeated or incomplete option: \(word).") }
      options[word] = value
    }
    guard !body.isEmpty else { throw .usage("Provide comment text or - for stdin.") }
    func number(_ key: String) throws(AgentCommandError) -> Int? {
      guard let value = options[key] else { return nil }
      guard let line = Int(value) else { throw .usage("Expected a line number for \(key).") }
      return line
    }
    let id = try options["--review"].map(reviewID)
    let line = try number("--line")
    let end = try number("--end-line")
    do {
      let target = try CommentTarget(
        reviewID: id, path: options["--file"], line: line, endLine: end, side: options["--side"])
      return .comment(target, body: body == ["-"] ? nil : body.joined(separator: " "), json: json)
    } catch {
      throw .usage(error.localizedDescription)
    }
  }

  static func reviewID(_ text: String) throws(AgentCommandError) -> ReviewID {
    guard let id = ReviewID(text: text) else { throw .usage("\(text) is not a review id, such as r2.") }
    return id
  }

  static func commentID(_ text: String) throws(AgentCommandError) -> CommentID {
    guard let id = CommentID(text: text) else { throw .usage("\(text) is not a comment id, such as c3.") }
    return id
  }
}

public enum AgentCommandError: Error, Equatable, Sendable, LocalizedError {
  case usage(String)

  public var errorDescription: String? {
    switch self {
    case let .usage(message): message
    }
  }
}

/// Runs a review command and says what to print and how to exit.
public struct AgentCommandResult: Equatable, Sendable {
  public var output: String
  public var error: String?
  public var exitCode: Int32
}

extension AgentReviews {
  /// Runs every command except `mcp`, which serves until its input closes.
  public func run(_ command: AgentCommand, standardInput: () -> String) async -> AgentCommandResult {
    do throws(AgentError) {
      switch command {
      case let .showReview(id, json):
        let report = try await showReview(id)
        return Self.success(json ? try Self.json(report) : Render.review(report))
      case let .listReviews(all, json):
        let summaries = try await listReviews(all: all)
        return Self.success(json ? try Self.json(summaries) : Render.list(summaries))
      case let .showThread(id, json):
        let report = try await showThread(id)
        return Self.success(json ? try Self.json(report) : Render.thread(report))
      case let .comment(target, body, json):
        let created = try await createComment(target, body: body ?? standardInput())
        return Self.success(json ? try Self.json(created) : created.message)
      case let .reply(id, body, addressed):
        let text = body ?? standardInput()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentError.emptyBody }
        return Self.success(Render.write(try await reply(to: id, body: text, addressed: addressed), verb: "Replied to"))
      case let .addressed(ids):
        return Self.success(Render.write(try await markAddressed(ids), verb: "Marked addressed:"))
      case .mcp:
        return AgentCommandResult(output: "", error: "mcp serves until its input closes.", exitCode: 2)
      }
    } catch {
      return AgentCommandResult(output: "", error: error.errorDescription ?? "\(error)", exitCode: 1)
    }
  }

  static func success(_ output: String) -> AgentCommandResult {
    AgentCommandResult(output: output, error: nil, exitCode: 0)
  }

  static func json(_ value: some Encodable) throws(AgentError) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    do {
      return String(decoding: try encoder.encode(value), as: UTF8.self)
    } catch {
      throw .other("Could not encode JSON: \(error.localizedDescription)")
    }
  }
}

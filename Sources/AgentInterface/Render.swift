import Foundation

/// The markdown agents read: compact, one heading per thread, ids first (see docs/agentic-features.md).
public enum Render {
  public static func review(_ report: ReviewReport) -> String {
    var out = "# Diffraction review \(report.id)\n\n"
    out += "This review is from Diffraction.\n"
    out += "- Worktree: `\(report.worktree)`\n"
    out += "- Compares: \(report.comparison) (base `\(report.base.prefix(10))`), round \(report.round)\n"
    if let approved = report.approvedRound {
      out += "- Approved: the user approved your changes in round \(approved), with no further changes requested.\n"
    }
    if let checkpoint = report.checkpointRound {
      out += "- Round \(checkpoint) · Checkpoint: the user reviewed up to here and asked for nothing.\n"
    }
    out += "- Open: \(list(report.open))"
    let waiting = report.threads.filter { $0.status == "awaiting_user" }.map(\.id)
    if !waiting.isEmpty { out += " · Waiting for the user: " + list(waiting) }
    if !report.addressed.isEmpty { out += " · Addressed, waiting for the user: \(list(report.addressed))" }
    if !report.resolved.isEmpty { out += " · Resolved: \(list(report.resolved))" }
    out += "\n\n"
    if report.open.isEmpty && !waiting.isEmpty {
      out += "No user requests are open. Wait for the user to answer agent comments.\n"
    } else if report.approvedRound != nil && report.open.isEmpty {
      out += "There is nothing to do: the user approved the changes and no comment is open.\n"
    } else {
      out += "For each open comment, make the change it asks for, then call `reply` with its id, a one-line summary, "
      out += "and `addressed: true`. If the user replied in a thread, answer their latest reply, which comes last. "
      out += "If you disagree or need an answer, reply with `addressed: false` and leave the code as it is.\n"
    }
    for thread in report.threads {
      out += "\n" + Render.thread(thread, heading: "##")
    }
    if !report.otherOpenReviews.isEmpty {
      out += "\nOther reviews with open comments: \(list(report.otherOpenReviews)).\n"
    }
    return out
  }

  public static func thread(_ thread: ThreadReport, heading: String = "#") -> String {
    var out = "\(heading) \(thread.id) · \(location(thread)) · \(thread.status)\n\n"
    if thread.latestFrom == "user" && !thread.replies.isEmpty {
      out += "The user replied after you. Answer their latest reply, the last message below.\n\n"
    }
    if thread.author == "agent" { out += "**Agent comment:**\n" }
    out += quote(thread.comment) + "\n"
    if let file = thread.file { out += "\n\(file)\n" }
    if let now = thread.codeNow {
      switch now.status {
      case "moved":
        let place = now.path.map { "in \($0) at" } ?? "at"
        out += "\nThe commented code has moved. It is now \(place) lines \(now.lines?.text ?? "?").\n"
      case "changed":
        let place = now.path.map { "in \($0) at" } ?? "at"
        out += "\nThe commented code has changed since the comment. It is now \(place) lines \(now.lines?.text ?? "?").\n"
      case "outdated": out += "\nThe commented code is no longer in the file. The quoted lines are what the user saw.\n"
      case "file_gone": out += "\nThe file is no longer in the diff. The quoted lines are what the user saw.\n"
      case "unknown": out += "\nThe current code could not be read. The quoted lines are what the user saw.\n"
      default:
        if let path = now.path { out += "\nThe file is now \(path).\n" }
        // Unchanged code that edits above have pushed down or up.
        if let now = now.lines, let then = thread.lines, now != then {
          out += "\nThe commented code is unchanged and is now at \(now.start == now.end ? "line" : "lines") \(now.text).\n"
        }
      }
    }
    if let context = thread.diffContext, !context.isEmpty {
      out += "\n```diff\n" + diffBlock(context) + "```\n"
    } else if let quoted = thread.quotedLines, !quoted.isEmpty, let lines = thread.lines {
      let numbered = quoted.enumerated().map { "\(lines.start + $0.offset)  \($0.element)" }
      out += "\n```\n" + numbered.joined(separator: "\n") + "\n```\n"
    }
    for (index, reply) in thread.replies.enumerated() {
      let latest = index == thread.replies.count - 1 ? ", latest" : ""
      out += "\n**\(reply.author == "agent" ? "Agent" : "User") reply\(latest):**\n" + quote(reply.body) + "\n"
    }
    return out
  }

  public static func write(_ report: WriteReport, verb: String) -> String {
    let done = report.updated.map { "\($0.id) (\($0.status))" }.joined(separator: ", ")
    let open =
      report.stillOpen.isEmpty
      ? "No comments in \(report.reviewID) are still open." : "Still open in \(report.reviewID): \(list(report.stillOpen))."
    return "\(verb) \(done). \(open)"
  }

  public static func list(_ summaries: [ReviewSummary]) -> String {
    guard !summaries.isEmpty else { return "No reviews with open comments. Use --all to list every review." }
    return summaries.map { summary in
      var parts = ["\(summary.open) open"]
      if summary.awaitingUser > 0 { parts.append("\(summary.awaitingUser) waiting for user") }
      if summary.addressed > 0 { parts.append("\(summary.addressed) addressed") }
      if summary.resolved > 0 { parts.append("\(summary.resolved) resolved") }
      if summary.drafts > 0 { parts.append("\(summary.drafts) draft\(summary.drafts == 1 ? "" : "s")") }
      if summary.approved { parts.append("approved") }
      if summary.closed { parts.append("closed") }
      return "\(summary.id)  \(summary.comparison)  \(summary.worktree)  \(parts.joined(separator: ", "))"
    }
    .joined(separator: "\n")
  }

  static func location(_ thread: ThreadReport) -> String {
    switch thread.scope {
    case "review": return "whole review"
    case "file": return "`\(thread.path ?? "?")` (whole file)"
    default:
      let side = thread.side == "old" ? "old side, the base" : "new side"
      let lines = thread.lines.map { ($0.start == $0.end ? "line " : "lines ") + $0.text } ?? "?"
      return "`\(thread.path ?? "?")` \(lines) (\(side))"
    }
  }

  static func list(_ ids: [String]) -> String { ids.isEmpty ? "none" : ids.joined(separator: ", ") }

  static func quote(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
  }

  /// A unified diff with old and new line numbers. The commented lines carry ▶.
  static func diffBlock(_ lines: [DiffLine]) -> String {
    let width = max(3, lines.compactMap { [$0.old, $0.new].compactMap { $0 }.max() }.max().map { String($0).count } ?? 3)
    func number(_ value: Int?) -> String {
      let text = value.map(String.init) ?? ""
      return String(repeating: " ", count: width - text.count) + text
    }
    return lines.map { line in
      "\(line.marker)\(number(line.old)) \(number(line.new)) \(line.commented ? "\u{25B6}" : "\u{2502}") \(line.text)\n"
    }
    .joined()
  }
}

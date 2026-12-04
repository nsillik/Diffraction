import ReviewStore
import SwiftUI

/// The trailing inspector: the review's threads by status, with a click to jump to each in the diff.
///
/// An outdated thread has no place in the diff, so it opens here instead, with the lines it was written on.
public struct ReviewInspector: View {
  let threads: [ThreadModel]
  /// The review's rounds, newest first.
  let rounds: [RoundSummary]
  let problem: String?
  /// Whose turn it is in the sent threads, such as "sent in round 2, waiting for the agent" (issue #46).
  let agentStatus: String?
  /// Where Send to Agent goes, in full, since the toolbar shortens a long session name (issue #48).
  let sessionName: String?
  let select: (ThreadModel) -> Void
  /// Puts the keys in the note field.
  let commentOnReview: () -> Void
  /// The note being written at the bottom, which becomes a review comment.
  let note: ComposerModel
  /// Why the review takes no comments now, or nil if it does.
  let noteRestriction: String?
  /// The diff's text scale, for a thread opened here. The list itself follows the system's text size.
  let threadTextScale: CGFloat
  @State private var opened: Set<CommentID> = []

  public init(
    threads: [ThreadModel], rounds: [RoundSummary] = [], problem: String?, agentStatus: String? = nil,
    sessionName: String? = nil, threadTextScale: CGFloat = 1, note: ComposerModel, noteRestriction: String? = nil,
    select: @escaping (ThreadModel) -> Void, commentOnReview: @escaping () -> Void
  ) {
    self.threads = threads
    self.agentStatus = agentStatus
    self.sessionName = sessionName
    self.threadTextScale = threadTextScale
    self.rounds = rounds
    self.problem = problem
    self.select = select
    self.commentOnReview = commentOnReview
    self.note = note
    self.noteRestriction = noteRestriction
  }

  /// Threads grouped by status, in the order they were written.
  public static func sections(_ threads: [ThreadModel]) -> [(status: CommentStatus, threads: [ThreadModel])] {
    CommentStatus.allCases.compactMap { status in
      let matching = threads.filter { $0.comment.status == status }
      return matching.isEmpty ? nil : (status, matching)
    }
  }

  public var body: some View {
    VStack(spacing: 0) {
      list
      Divider()
      NoteField(model: note, restriction: noteRestriction)
        .environment(\.commentTextScale, threadTextScale)
    }
  }

  private var list: some View {
    List {
      Section {
        if let problem {
          Label(problem, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
        }
        if let sessionName {
          Label(sessionName, systemImage: "terminal")
            .help("Send to Agent pushes the review to \(sessionName)")
            .accessibilityLabel("Agent session: \(sessionName)")
        }
        Text(summary)
          .foregroundStyle(.secondary)
        Button("Comment on Review", systemImage: "plus.bubble", action: commentOnReview)
          .buttonStyle(.borderless)
          .disabled(noteRestriction != nil)
          .help(noteRestriction ?? "Write a note to the agent below (\u{2303}\u{2325}\u{2318}C)")
      }
      ForEach(Self.sections(threads), id: \.status) { section in
        Section(title(section.status)) {
          ForEach(section.threads) { thread in
            InspectorRow(thread: thread, isOpen: isOpen(thread), threadTextScale: threadTextScale)
              .contentShape(Rectangle())
              .onTapGesture { tapped(thread) }
              .accessibilityAddTraits(.isButton)
              .accessibilityAction { tapped(thread) }
          }
        }
      }
      if !rounds.isEmpty {
        Section("Rounds") {
          ForEach(rounds) { round in RoundRow(round: round) }
        }
      }
    }
    .overlay {
      if threads.isEmpty && problem == nil {
        ContentUnavailableView(
          "No Comments", systemImage: "text.bubble",
          description: Text("Click a line number, press c, or use the gutter's + to comment on a line. Write a note below to comment on the review."))
      }
    }
  }

  private var summary: String {
    let drafts = threads.count { $0.comment.isDraft }
    let open = threads.count { $0.comment.status == .open }
    let outdated = threads.count { $0.isOutdated }
    var parts = ["\(threads.count) \(threads.count == 1 ? "thread" : "threads")", "\(open) open"]
    if drafts > 0 { parts.append("\(drafts) \(drafts == 1 ? "draft" : "drafts")") }
    if outdated > 0 { parts.append("\(outdated) outdated") }
    let pending = threads.count { $0.isPlacementPending }
    if pending > 0 { parts.append("\(pending) not placed yet") }
    if let agentStatus { parts.append(agentStatus) }
    if let approved = Self.approvedRound(in: rounds, threads: threads) {
      parts.append("approved in round \(approved.number)")
    }
    return parts.joined(separator: ", ")
  }

  /// The round whose approval stands, if any. Rounds are newest first. An approval stands until the next round
  /// sent, or until the user reopens a thread from before it; the approval's own notes are open by design. A
  /// checkpoint after it sends nothing.
  public static func approvedRound(in rounds: [RoundSummary], threads: [ThreadModel]) -> RoundSummary? {
    guard let latest = rounds.first(where: { !$0.checkpoint }), latest.approved,
      !threads.contains(where: { thread in
        thread.comment.status == .open && !thread.comment.isDraft
          && (thread.comment.roundID != latest.roundID || thread.thread.replies.last?.author == .user)
      })
    else { return nil }
    return latest
  }

  private func title(_ status: CommentStatus) -> String {
    switch status {
    case .open: "Open"
    case .addressed: "Addressed"
    case .resolved: "Resolved"
    }
  }

  /// A thread opened here closes when it returns to the diff, which then shows it.
  private func isOpen(_ thread: ThreadModel) -> Bool {
    thread.opensInInspector && opened.contains(thread.id)
  }

  private func tapped(_ thread: ThreadModel) {
    // A thread that is not in the diff opens here instead.
    if thread.opensInInspector {
      if opened.contains(thread.id) { opened.remove(thread.id) } else { opened.insert(thread.id) }
    } else {
      select(thread)
    }
  }
}

/// One thread in the inspector: where it points, how its code changed, and the start of its text. An
/// outdated thread that is open shows the lines it was written on and the whole thread.
struct InspectorRow: View {
  let thread: ThreadModel
  let isOpen: Bool
  let threadTextScale: CGFloat

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        Text(thread.comment.id.description)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .fixedSize()
        Text(thread.anchorDescription)
          .font(.caption)
          .lineLimit(1)
          .truncationMode(.head)
        Spacer(minLength: 0)
        if thread.comment.isDraft { Badge(text: "Draft", color: .secondary) }
        if thread.isPlacementPending {
          Badge.notPlacedYet
        } else if let status = thread.anchor?.status, status != .current {
          Badge(anchor: status)
        }
      }
      InlineCodeText(firstLine)
        .font(.callout)
        .lineLimit(2)
      if !thread.thread.replies.isEmpty {
        Text(thread.thread.replies.count == 1 ? "1 reply" : "\(thread.thread.replies.count) replies")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if isOpen {
        if let quoted = thread.comment.quotedLines {
          Text(verbatim: quoted)
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary.opacity(0.5)))
            .accessibilityLabel("Lines it was written on: \(quoted)")
        }
        ThreadView(model: thread)
          .environment(\.commentTextScale, threadTextScale)
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: isOpen ? .contain : .combine)
  }

  /// A parsed comment's first line, with its inline code styled. A click on the row selects the thread, so
  /// links are text here.
  static func preview(_ content: MarkdownContent) -> AttributedString {
    var line = content.firstLine
    line.link = nil
    return line
  }

  /// The comment's first line of text, without Markdown markers once it has been parsed, with its inline code
  /// styled and its links as text.
  private var firstLine: AttributedString {
    if let content = MarkdownCache.shared.content(for: thread.comment.body) { return Self.preview(content) }
    let text = thread.comment.body
    return AttributedString(text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? "")
  }
}

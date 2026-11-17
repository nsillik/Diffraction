import ReviewStore
import SwiftUI

/// Offers the Claude Code sessions working in a review's worktree: when Send finds several, or when the user
/// changes the review's session (see docs/agentic-features.md, "Choosing the session").
///
/// Each row shows enough to tell sessions apart: the name, the directory, what it is doing, and when it was
/// last active.
struct SessionPickerView: View {
  let choice: WindowReviewModel.SessionChoice
  let worktree: String
  /// The session the review is tied to now, which starts selected.
  let tiedSession: String?
  /// A session, or nil to copy the prompt.
  let choose: (ClaudeSession?) -> Void
  let automatic: () -> Void
  let cancel: () -> Void

  @State private var selection: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(choice.purpose == .send ? "Send to Which Session?" : "Choose the Review's Session")
          .font(.headline)
        Text(explanation)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      if let problem = choice.problem {
        Label(problem, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 120)
      } else if choice.sessions.isEmpty {
        ContentUnavailableView(
          "No Claude Code Sessions Here", systemImage: "terminal",
          description: Text("Start Claude Code in this worktree, or copy the prompt."))
          .frame(minHeight: 160)
      } else {
        List(choice.sessions, selection: $selection) { session in
          SessionRow(session: session, worktree: worktree)
            .tag(session.id)
        }
        .frame(minHeight: 160)
      }

      HStack {
        if choice.purpose == .change {
          Button("Choose Automatically", action: automatic)
            .help("Send to the one session working in this worktree, and ask when there are several")
        }
        Spacer()
        Button("Cancel", role: .cancel, action: cancel)
          .keyboardShortcut(.cancelAction)
        Button(choice.purpose == .send ? "Copy Prompt Instead" : "Always Copy the Prompt") { choose(nil) }
          .help("Put the prompt on the clipboard for this review, rather than pushing it")
        Button(choice.purpose == .send ? "Send" : "Use Session") {
          choose(choice.sessions.first { $0.id == selection })
        }
        .keyboardShortcut(.defaultAction)
        .disabled(selection == nil)
      }
    }
    .padding(20)
    .frame(width: 520)
    .onAppear {
      selection = choice.sessions.first { $0.id == tiedSession }?.id ?? choice.sessions.first?.id
    }
  }

  private var explanation: String {
    switch choice.purpose {
    case .send:
      "Several Claude Code sessions are working in this worktree. The review goes to the one you choose, and so do its later rounds."
    case .change:
      "Send to Agent pushes the review's prompt into this session. Sessions working in this worktree are listed."
    }
  }
}

private struct SessionRow: View {
  let session: ClaudeSession
  let worktree: String

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(WindowReviewModel.displayName(session))
        .lineLimit(1)
      Text(details)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }

  private var details: String {
    var parts = [directory, activity]
    if let lastActive = session.updatedAt ?? session.startedAt {
      parts.append("active \(lastActive.formatted(.relative(presentation: .named)))")
    }
    if let version = session.version, !ClaudeVersion.tested.contains(version) {
      parts.append("Claude Code \(version), untested")
    }
    return parts.joined(separator: " · ")
  }

  /// The session's directory, relative to the worktree.
  private var directory: String {
    guard session.cwd != worktree, session.cwd.hasPrefix(worktree + "/") else { return "This worktree" }
    return String(session.cwd.dropFirst(worktree.count + 1))
  }

  private var activity: String {
    if session.isWaitingOnPermission { return "Waiting on a permission prompt" }
    switch session.status {
    case "busy": return "Working"
    case "waiting": return "Waiting for input"
    case "idle": return "Idle"
    default: return "Running"
    }
  }
}

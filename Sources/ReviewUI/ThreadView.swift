import ReviewStore
import SwiftUI

/// One comment thread: the comment, its replies, and a reply composer. Used inline in the diff and, from
/// milestone 2's inspector, in the inspector.
///
/// It draws no Liquid Glass, because threads are part of the content (see docs/ux.md, "Principles").
public struct ThreadView: View {
  @Bindable var model: ThreadModel
  @State private var isConfirmingDelete = false
  @Environment(\.commentSpacing) private var spacing

  public init(model: ThreadModel) {
    self.model = model
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if !model.isCollapsed {
        Divider()
        VStack(alignment: .leading, spacing: spacing.betweenMessages) {
          MessageView(
            author: model.comment.author, session: model.comment.authorSession, date: model.comment.createdAt,
            edited: model.comment.updatedAt > model.comment.createdAt.addingTimeInterval(1)
          ) {
            if model.isEditing {
              editor
            } else {
              MarkdownView(model.comment.body)
            }
          }
          ForEach(model.thread.replies) { reply in
            MessageView(author: reply.author, session: reply.authorSession, date: reply.createdAt, edited: false) {
              MarkdownView(reply.body)
            }
          }
        }
        .padding(.horizontal, spacing.horizontal)
        .padding(.vertical, spacing.vertical)
        if let error = model.errorMessage {
          Text(error)
            .commentFont(size: 12)
            .foregroundStyle(.red)
            .padding(.horizontal, spacing.horizontal)
            .padding(.bottom, spacing.vertical)
        }
        if model.canReply, !model.isEditing {
          Divider()
          replyComposer
        }
      }
    }
    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Comment thread on \(model.anchorDescription)")
  }

  private var header: some View {
    ThreadHeaderLayout(titleWidth: spacing.headerTitle, locationWidth: spacing.headerLocation) {
      HStack(spacing: 6) {
        Button {
          model.toggleCollapsed()
        } label: {
          Image(systemName: model.isCollapsed ? "chevron.right" : "chevron.down")
            .commentSymbol(width: 12)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(model.isCollapsed ? "Expand thread" : "Collapse thread")
        Text(model.comment.id.description)
          .commentFont(size: 11, design: .monospaced)
          .foregroundStyle(.secondary)
          .fixedSize()
        Text(model.anchorDescription)
          .commentFont(size: 11)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.head)
      }
      if model.comment.isDraft {
        Badge(text: "Draft", color: .secondary)
      }
      Badge(status: model.comment.status)
      if let status = model.anchor?.status, status != .current {
        Badge(anchor: status)
      }
      // Each control keeps its own space after it, so a count that gives way leaves none.
      HStack(spacing: 0) {
        if model.isCollapsed {
          // The count gives way in a narrow header, and the inspector's row has it too.
          ViewThatFits(in: .horizontal) {
            Text(model.thread.replies.isEmpty ? "" : "\(model.thread.replies.count + 1) messages")
              .commentFont(size: 11)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .padding(.trailing, 6)
            Color.clear.frame(width: 0, height: 0)
          }
        }
        statusButton
          .fixedSize()
          .padding(.trailing, 6)
        Menu {
          if model.comment.author == .user {
            Button("Edit Comment") { model.editTapped() }
          }
          Button("Delete Thread\u{2026}", role: .destructive) { isConfirmingDelete = true }
        } label: {
          Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .confirmationDialog("Delete thread \(model.comment.id.description)?", isPresented: $isConfirmingDelete) {
          Button("Delete Thread", role: .destructive) { Task { await model.deleteTapped() } }
        } message: {
          switch model.thread.replies.count {
          case 0: Text("The comment is deleted.")
          case 1: Text("The comment and its reply are deleted.")
          case let count: Text("The comment and its \(count) replies are deleted.")
          }
        }
      }
    }
    .commentControlSize()
    .padding(.horizontal, spacing.horizontal)
    .padding(.vertical, spacing.header)
  }

  @ViewBuilder private var statusButton: some View {
    if model.comment.status == .resolved {
      Button("Reopen") { Task { await model.reopenTapped() } }
        .disabled(model.isWorking)
    } else if !model.comment.isDraft {
      Button("Resolve") { Task { await model.resolveTapped() } }
        .disabled(model.isWorking)
    }
  }

  private var editor: some View {
    VStack(alignment: .trailing, spacing: 6) {
      CommentTextEditor(
        prompt: "Edit the comment", text: $model.editDraft, focusOnAppear: true, focusRequest: model.editFocusRequest
      ) {
        Task { await model.saveEditTapped() }
      } cancel: {
        model.cancelEditTapped()
      }
      HStack {
        Button("Cancel") { model.cancelEditTapped() }
        Button("Save") { Task { await model.saveEditTapped() } }
          .disabled(model.isWorking || model.editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      .commentControlSize()
    }
  }

  private var replyComposer: some View {
    VStack(alignment: .trailing, spacing: 6) {
      CommentTextEditor(
        prompt: "Reply\u{2026}", text: $model.replyDraft, focusOnAppear: false, focusRequest: model.replyFocusRequest
      ) {
        Task { await model.replyTapped() }
      } cancel: {
        model.leaveReplyTapped()
      }
      if !model.replyDraft.isEmpty {
        HStack {
          Button("Cancel") { model.cancelReplyTapped() }
          Button("Reply") { Task { await model.replyTapped() } }
            .disabled(model.isWorking || model.replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .commentControlSize()
      }
    }
    .padding(.horizontal, spacing.horizontal)
    .padding(.vertical, spacing.vertical)
  }
}

/// A new comment being written, in place below its line, file header, or at the top of the diff.
public struct ComposerView: View {
  @Bindable var model: ComposerModel
  @Environment(\.commentSpacing) private var spacing

  public init(model: ComposerModel) {
    self.model = model
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text(model.title)
          .commentFont(size: 11)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.head)
        if let status = model.anchorStatus, status != .current {
          Badge(anchor: status)
        }
      }
      CommentTextEditor(
        prompt: "Write a comment. Markdown works.", text: $model.text, focusOnAppear: true,
        focusRequest: model.focusRequest
      ) {
        Task { await model.submitTapped() }
      } cancel: {
        model.escapePressed()
      }
      if let error = model.errorMessage {
        Text(error).commentFont(size: 12).foregroundStyle(.red)
      }
      HStack {
        Text("\u{2318}\u{21A9} to comment, Esc to close and keep the text")
          .commentFont(size: 11)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Cancel") { model.cancelTapped() }
        Button("Comment") { Task { await model.submitTapped() } }
          .disabled(!model.canSubmit)
      }
      .commentControlSize()
    }
    .padding(.horizontal, spacing.horizontal)
    .padding(.vertical, spacing.vertical)
    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.6)))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(model.title)
  }
}

/// The author, time, and text of one message.
struct MessageView<Content: View>: View {
  let author: Author
  let session: String?
  let date: Date
  let edited: Bool
  @ViewBuilder let content: () -> Content
  @Environment(\.commentSpacing) private var spacing

  var body: some View {
    VStack(alignment: .leading, spacing: spacing.belowAuthor) {
      // With large text in a narrow thread, the time goes below the author, so it can still be read.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 6) {
          name
          time
          editedLabel
        }
        VStack(alignment: .leading, spacing: 2) {
          name
          HStack(spacing: 6) {
            time
            editedLabel
          }
        }
        VStack(alignment: .leading, spacing: 2) {
          name
          time
          editedLabel
        }
      }
      content()
        .commentFont(size: 12)
        .textSelection(.enabled)
    }
    .accessibilityElement(children: .combine)
  }

  private var name: some View {
    HStack(spacing: 6) {
      Image(systemName: author == .agent ? "sparkles" : "person.fill")
        .foregroundStyle(author == .agent ? Color.purple : Color.accentColor)
        .commentSymbol(width: 14)
        .accessibilityHidden(true)
      Text(author == .agent ? "Agent" : "You")
        .commentFont(size: 11, weight: .semibold)
        .lineLimit(1)
    }
  }

  private var time: some View {
    Text(date, format: .relative(presentation: .named))
      .commentFont(size: 10)
      .foregroundStyle(.secondary)
      .help(date.formatted(date: .complete, time: .shortened))
  }

  @ViewBuilder private var editedLabel: some View {
    if edited {
      Text("edited").commentFont(size: 10).foregroundStyle(.secondary)
    }
  }
}

struct Badge: View {
  let text: String
  let color: Color

  init(text: String, color: Color) {
    self.text = text
    self.color = color
  }

  /// Re-anchoring ran out of time before placing the comment (issue #62).
  static var notPlacedYet: some View {
    Badge(text: "Not Placed Yet", color: .secondary)
      .help("Placing this comment in the diff took too long. The next refresh tries again.")
  }

  /// A non-current anchor is always labelled, so no comment moves silently.
  init(anchor: AnchorStatus) {
    switch anchor {
    case .current: self.init(text: "Current", color: .secondary)
    case .moved: self.init(text: "Moved", color: .purple)
    case .changed: self.init(text: "Changed", color: .orange)
    case .outdated: self.init(text: "Outdated", color: .red)
    }
  }

  init(status: CommentStatus) {
    switch status {
    case .open: self.init(text: "Open", color: .blue)
    case .addressed: self.init(text: "Addressed", color: .orange)
    case .resolved: self.init(text: "Resolved", color: .green)
    }
  }

  var body: some View {
    Text(text)
      .commentFont(size: 10, weight: .semibold)
      .lineLimit(1)
      .minimumScaleFactor(0.5)
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .foregroundStyle(color)
      .background(Capsule().fill(color.opacity(0.15)))
      // In a row, the text beside it gives way first.
      .layoutPriority(1)
  }
}

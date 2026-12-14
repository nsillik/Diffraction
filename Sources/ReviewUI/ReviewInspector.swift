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
  /// The thread last clicked, which stays marked and in view as activity reorders the list.
  @State private var selected: CommentID?
  /// Where the selected thread's row is on screen. A reader who scrolled away from it is not pulled back.
  @State private var selectedRow = SelectedRow()
  /// Where the list last placed each thread. It follows the threads a moment late (see ``followThreads()``).
  @State private var placements: [CommentID: Placement] = [:]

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

  /// What decides a thread's place in the list: its section, then its latest activity. An approval resolves
  /// many threads at once, so the latest reply or edit comes next.
  struct Placement: Hashable {
    var status: CommentStatus
    var lastActivityAt: Date
    var lastWrittenAt: Date

    @MainActor init(_ thread: ThreadModel) {
      status = thread.comment.status
      lastActivityAt = thread.thread.lastActivityAt
      lastWrittenAt = thread.thread.lastWrittenAt
    }
  }

  /// Threads grouped by status, each group with the latest activity first (issue #73).
  public static func sections(_ threads: [ThreadModel]) -> [(status: CommentStatus, threads: [ThreadModel])] {
    sections(threads, placements: [:])
  }

  /// Where threads belong now. A thread open in the inspector keeps its section and its place until it is closed,
  /// so it does not move while the reader is writing in it.
  static func placements(
    of threads: [ThreadModel], from placements: [CommentID: Placement], keeping opened: Set<CommentID>
  ) -> [CommentID: Placement] {
    var result: [CommentID: Placement] = [:]
    for thread in threads {
      let now = Placement(thread)
      if opened.contains(thread.id), let kept = placements[thread.id] {
        result[thread.id] = kept
      } else {
        result[thread.id] = now
      }
    }
    return result
  }

  /// A thread with no placement yet is placed as it is now if none has one, and otherwise waits to be placed.
  static func sections(
    _ threads: [ThreadModel], placements: [CommentID: Placement]
  ) -> [(status: CommentStatus, threads: [ThreadModel])] {
    let placed = threads.compactMap { thread in
      (placements.isEmpty ? Placement(thread) : placements[thread.id]).map { (thread: thread, placement: $0) }
    }
    .sorted {
      ($0.placement.lastActivityAt, $0.placement.lastWrittenAt, $0.thread.id)
        > ($1.placement.lastActivityAt, $1.placement.lastWrittenAt, $1.thread.id)
    }
    return CommentStatus.allCases.compactMap { status in
      let matching = placed.filter { $0.placement.status == status }.map(\.thread)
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
      ForEach(sections, id: \.status) { section in
        Section(title(section.status)) {
          ForEach(section.threads) { thread in
            InspectorRow(thread: thread, isOpen: isOpen(thread), threadTextScale: threadTextScale)
              .contentShape(Rectangle())
              .onTapGesture { tapped(thread) }
              .accessibilityAddTraits(selected == thread.id ? [.isButton, .isSelected] : .isButton)
              .accessibilityAction { tapped(thread) }
              .background { if selected == thread.id { SelectedRowReader(row: selectedRow) } }
              .listRowBackground(selected == thread.id ? SelectedRowBackground() : nil)
          }
        }
      }
      if !rounds.isEmpty {
        Section("Rounds") {
          ForEach(rounds) { round in RoundRow(round: round) }
        }
      }
    }
    .modifier(
      ScrollingTask(id: Self.placements(of: threads, from: placements, keeping: openThreads)) { await followThreads($0) })
    .overlay {
      if threads.isEmpty && problem == nil {
        ContentUnavailableView(
          "No Comments", systemImage: "text.bubble",
          description: Text("Click a line number, press c, or use the gutter's + to comment on a line. Write a note below to comment on the review."))
      }
    }
  }

  private var sections: [(status: CommentStatus, threads: [ThreadModel])] {
    Self.sections(threads, placements: placements)
  }

  /// Moves the threads to where they belong, once the list has drawn their new content: a row that grows and
  /// moves in one update while the keys are in it is drawn cut off. Threads that change in quick succession move
  /// together.
  ///
  /// A selected thread that can be seen stays where it is on screen, and the list scrolls under it.
  private func followThreads(_ scroll: ScrollViewProxy) async {
    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
    let top = selectedRow.top
    placements = Self.placements(of: threads, from: placements, keeping: openThreads)
    guard let top, let selected else { return }
    // A newer change must not cancel this.
    Task {
      if await keep(selected, at: top) { return }
      // A row that moved far away is not loaded, so it has no position to scroll by until the list shows it.
      scroll.scrollTo(selected)
      _ = await keep(selected, at: top)
    }
  }

  /// Keeps the selected thread at its place on screen while the list moves its rows, over the next frames. Stops if
  /// the reader selects another. Returns false if the list has not loaded the row.
  private func keep(_ thread: CommentID, at top: CGFloat) async -> Bool {
    var isLoaded = true
    for _ in 0..<3 {
      try? await Task.sleep(for: .milliseconds(16))
      guard selected == thread else { return true }
      isLoaded = selectedRow.scroll(toTop: top)
    }
    return isLoaded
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
        thread.thread.openForAgent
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

  private var openThreads: Set<CommentID> { Set(threads.filter(isOpen).map(\.id)) }

  private func tapped(_ thread: ThreadModel) {
    selected = thread.id
    // A thread that is not in the diff opens here instead.
    if thread.opensInInspector {
      if opened.contains(thread.id) { opened.remove(thread.id) } else { opened.insert(thread.id) }
    } else {
      // It may have been opened here before it was placed in the diff.
      opened.remove(thread.id)
      select(thread)
    }
  }
}

/// Runs a task that can scroll the list, again whenever `id` changes.
private struct ScrollingTask<ID: Equatable>: ViewModifier {
  let id: ID
  let action: (ScrollViewProxy) async -> Void

  func body(content: Content) -> some View {
    ScrollViewReader { proxy in
      content.task(id: id) { await action(proxy) }
    }
  }
}

/// The selected thread's row in the list. SwiftUI reports whether a list has loaded a row, not whether it can be
/// seen, so this asks the scroll view.
@MainActor
final class SelectedRow {
  weak var view: NSView?

  /// How far the row's top is below the top of the scroll view, or nil if less than a line of the row can be seen,
  /// clear of the toolbar and the pinned section header.
  var top: CGFloat? {
    guard let (frame, scrollView) = position else { return nil }
    let clip = scrollView.contentView
    var visibleTop = clip.bounds.minY + scrollView.contentInsets.top
    (scrollView.documentView as? NSTableView)?.enumerateAvailableRowViews { row, _ in
      if row.isFloating { visibleTop = max(visibleTop, row.convert(row.bounds, to: clip).maxY) }
    }
    let visibleBottom = clip.bounds.maxY - scrollView.contentInsets.bottom
    guard min(frame.maxY, visibleBottom) - max(frame.minY, visibleTop) >= min(frame.height, 16) else { return nil }
    return frame.minY - clip.bounds.minY
  }

  /// Scrolls so the row's top is that far below the top of the scroll view, as near as the list's ends allow.
  /// Returns false if the list has not loaded the row.
  func scroll(toTop top: CGFloat) -> Bool {
    guard let (frame, scrollView) = position else { return false }
    let clip = scrollView.contentView
    var bounds = clip.bounds
    bounds.origin.y = frame.minY - top
    bounds = clip.constrainBoundsRect(bounds)
    if abs(bounds.minY - clip.bounds.minY) >= 1 {
      clip.scroll(to: bounds.origin)
      scrollView.reflectScrolledClipView(clip)
    }
    return true
  }

  /// The row's frame in its scroll view's clip view.
  private var position: (frame: CGRect, scrollView: NSScrollView)? {
    guard let view, view.window != nil, let scrollView = view.enclosingScrollView else { return nil }
    return (view.convert(view.bounds, to: scrollView.contentView), scrollView)
  }
}

/// Tells a ``SelectedRow`` which view it is.
private struct SelectedRowReader: NSViewRepresentable {
  let row: SelectedRow

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    row.view = view
    return view
  }

  func updateNSView(_ view: NSView, context: Context) { row.view = view }
}

private struct SelectedRowBackground: View {
  var body: some View {
    RoundedRectangle(cornerRadius: 6).fill(.quaternary).padding(.horizontal, 8)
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
        if thread.comment.author == .agent { Badge(text: "Agent", color: .purple) }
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

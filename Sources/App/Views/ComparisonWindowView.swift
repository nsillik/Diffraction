import DiffViewer
import Git
import ReviewStore
import ReviewUI
import SwiftUI

struct ComparisonWindowView: View {
  @Bindable var model: ComparisonWindowModel
  @AppStorage(DiffFont.sizeKey) private var diffTextSize = Double(DiffFont.defaultSize)
  /// The window's width, which decides whether the search field fits beside Send to Agent.
  @State private var windowWidth: CGFloat = 0
  /// The narrowest window that shows the whole search field with every trailing item, measured with the
  /// session button's longest usual name, "Any Session Here".
  static let searchFieldMinimumWindowWidth: CGFloat = 1_250

  /// Whether the window is too narrow for the search field in the toolbar, so it goes in the find bar.
  private var searchInFindBar: Bool { windowWidth > 0 && windowWidth < Self.searchFieldMinimumWindowWidth }

  var body: some View {
    NavigationSplitView {
      SidebarView(
        model: model.activeSidebar, content: model.content, liveUpdatesProblem: model.liveUpdatesProblem,
        reviewSummary: model.review?.summary,
        lastSend: model.review?.lastSend,
        deliveryState: model.review?.deliveryState,
        agentWasBusy: model.review?.lastRoundAgentWasBusy == true,
        retryLiveUpdates: { Task { await model.liveUpdatesRetryTapped() } },
        baseMove: model.review?.lastBaseMove.map(SidebarView.baseMoveText),
        undoCheckpoint: model.review?.undoableCheckpoint == nil ? nil : { Task { await model.undoMarkAsReviewedTapped() } },
        toggleViewed: { model.viewedToggled($0) },
        matchCounts: model.searchMatchCounts,
        commits: model.commits,
        selectedCommit: model.commitDiff?.commit.id,
        selectCommit: { model.commitSelected($0) },
        selection: Binding(get: { model.selectedFilePath }, set: { model.sidebarFileSelected($0) })
      )
      .paneSizeFromColumnOnly()
      .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 420)
    } detail: {
      DiffDetailView(model: model, searchInFindBar: searchInFindBar)
        .paneSizeFromColumnOnly()
    }
    .inspector(isPresented: $model.isInspectorPresented) {
      Group {
        if let review = model.review {
          ReviewInspector(
            threads: review.threads, rounds: review.roundSummaries, problem: review.problem,
            agentStatus: review.agentStatus, sessionName: review.review == nil ? nil : review.targetDescription,
            // A thread opened in the inspector follows the diff's text size; the list follows the system's.
            threadTextScale: DiffFont(size: CGFloat(diffTextSize)).scale,
            note: review.note, noteRestriction: model.noteRestriction,
            select: { thread in
              // Threads sit in the review's diff, so reading one leaves the changes since the round.
              model.showWholeReview()
              review.jump(to: thread)
            },
            commentOnReview: { review.commentOnReview() })
        } else {
          InspectorPlaceholderView()
        }
      }
      .paneSizeFromColumnOnly()
      .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
    .navigationTitle(model.title)
    .navigationSubtitle(model.subtitle)
    .toolbar {
      ToolbarItemGroup(placement: .principal) {
        Toggle(
          isOn: Binding(get: { model.changesSince != nil }, set: { _ in model.changesSinceToggled() })
        ) {
          Label("Changes Since \(model.changesSinceName)", systemImage: "clock.arrow.circlepath")
        }
        .toggleStyle(.button)
        .disabled(!model.canShowChangesSince)
        .help(model.changesSinceHelp)
        Picker(
          "Layout",
          selection: Binding(
            get: { model.layout },
            set: { layout in
              model.layoutChosen(layout)
              ComparisonWindowModel.rememberLayout(layout)
            })
        ) {
          Label("Side by Side", systemImage: "rectangle.split.2x1").tag(DiffDocument.Layout.sideBySide)
          Label("Unified", systemImage: "rectangle.grid.1x2").tag(DiffDocument.Layout.unified)
        }
        .pickerStyle(.segmented)
        .help("Show the diff side by side, or unified in one column (⌥⌘U)")
        Toggle(isOn: Binding(get: { model.ignoresWhitespace }, set: { _ in Task { await model.whitespaceToggled() } })) {
          Label("Hide Whitespace Changes", systemImage: "text.word.spacing")
        }
        .toggleStyle(.button)
        .help(model.ignoresWhitespace ? "Show whitespace changes again" : "Hide changes that are only whitespace")
        Button {
          model.activeDiff?.previousChange()
        } label: {
          Label("Previous Change", systemImage: "chevron.up")
        }
        .help("Go to the previous change")
        .disabled(model.activeDiff?.canGoToPreviousChange != true)
        Button {
          model.activeDiff?.nextChange()
        } label: {
          Label("Next Change", systemImage: "chevron.down")
        }
        .help("Go to the next change")
        .disabled(model.activeDiff?.canGoToNextChange != true)
      }
      // The trailing items, in three groups (issue #48): Reload and search share one capsule; the session
      // button and Send to Agent are the review's actions, each on its own; the inspector toggle is alone at the
      // trailing end. Neighbouring items share a capsule unless they hide the shared background, as the session
      // button and Send do. Send and its ▾ share one capsule that they draw themselves. `ToolbarSpacer` cannot
      // split them here: SwiftUI places every spacer at the leading end, beside the sidebar toggle, whatever
      // its placement. Every item keeps one width whatever it says, so nothing in the toolbar changes size as
      // the review changes (issue #47).
      ToolbarItem(placement: .primaryAction) {
        Button {
          Task { await model.reloadButtonTapped() }
        } label: {
          Label("Reload", systemImage: "arrow.clockwise")
        }
        .help("Reload the diff")
      }
      ToolbarItem(placement: .primaryAction) {
        if !searchInFindBar {
          DiffSearchField(model: model)
            .frame(width: 140)
        } else {
          Button {
            model.findRequested()
          } label: {
            Label("Search Diff", systemImage: "magnifyingglass")
          }
          .help("Search the diff (\u{2318}F)")
        }
      }
      ToolbarItem(placement: .primaryAction) {
        SessionButton(
          name: model.review?.targetDescription ?? "Agent Session", agent: model.review?.targetAgent,
          isEnabled: model.review?.review != nil, showsTitle: !searchInFindBar
        ) {
          Task { await model.review?.chooseSessionTapped() }
        }
      }
      // Not part of the diff tools' capsule. Hiding the shared background also hides the button's bezel.
      .sharedBackgroundVisibility(.hidden)
      ToolbarItem(placement: .primaryAction) {
        // One item, so the ▾ always sits beside the button and both keep their widths (issues #48 and #63).
        let primary = PrimaryReviewButton(review: model.review, canApprove: model.canApprove) {
          Task { await model.primaryReviewActionTapped() }
        }
        ReviewActionsCapsule(isProminent: primary.isEnabled) {
          primary
          ReviewActionsMenu(model: model)
        }
      }
      // It draws its own capsule. A disabled button would otherwise join the inspector toggle's.
      .sharedBackgroundVisibility(.hidden)
      ToolbarItem(placement: .primaryAction) {
        InspectorToggle(model: model)
      }
    }
    .sheet(item: sessionChoice) { choice in
      if let review = model.review {
        SessionPickerView(
          choice: choice, worktree: review.key.worktree, tiedSession: review.review?.agentSession,
          choose: { session in Task { await review.sessionChosen(session) } },
          automatic: { Task { await review.automaticSessionChosen() } },
          cancel: { review.sessionChoiceCancelled() })
      }
    }
    .sheet(
      isPresented: Binding(
        get: { model.changesSince?.isEnteringRevision == true },
        set: { model.changesSince?.isEnteringRevision = $0 })
    ) {
      ChangesSinceRevisionView(
        choose: { await model.changesSinceRevisionEntered($0) },
        close: { model.changesSince?.isEnteringRevision = false })
    }
    .task { await model.task() }
  }

  private var sessionChoice: Binding<WindowReviewModel.SessionChoice?> {
    Binding(
      get: { model.review?.sessionChoice },
      set: { value in
        // Dismissing the sheet cancels only a choice that is still open.
        if value == nil, model.review?.sessionChoice != nil { model.review?.sessionChoiceCancelled() }
      })
  }
}

struct SidebarView: View {
  @Bindable var model: SidebarModel
  let content: ComparisonWindowModel.Content
  let liveUpdatesProblem: ComparisonWindowModel.LiveUpdatesProblem?
  /// The draft's comment count, or why comments are unavailable.
  var reviewSummary: WindowReviewModel.Summary?
  /// What the last send did.
  var lastSend: WindowReviewModel.SendOutcome?
  /// Whether the last pushed round has reached the agent.
  var deliveryState: WindowReviewModel.DeliveryState?
  /// Whether the agent was working when the last round was sent.
  var agentWasBusy = false
  let retryLiveUpdates: () -> Void
  /// What the footer says after the review's base moved with a rebase (issue #60).
  var baseMove: String?
  /// Takes back the checkpoint the footer reports, while it can be.
  var undoCheckpoint: (() -> Void)?
  var toggleViewed: (String) -> Void = { _ in }
  /// Each file's search matches, by path, while a search is on.
  var matchCounts: [String: FileMatchCount] = [:]
  /// A range's commits, oldest first, listed above the files for stepping through.
  var commits: [CommitSummary] = []
  var selectedCommit: ObjectID?
  var selectCommit: (ObjectID?) -> Void = { _ in }
  @Binding var selection: String?
  /// Whether folders show as a full-depth tree rather than one group per folder (see Settings).
  @AppStorage(SidebarView.fullTreeKey) private var showsFullTree = false
  /// Folders the reader collapsed. Every other folder is expanded, so a folder that appears later, such as
  /// one an agent just created, starts expanded and shows its new files.
  @State private var collapsedFolders: Set<String> = []

  static let fullTreeKey = "SidebarFullTree"

  var body: some View {
    list
      .onAppear { model.showsFullTree = showsFullTree }
      .onChange(of: showsFullTree) { model.showsFullTree = showsFullTree }
      .searchable(text: $model.filterText, placement: .sidebar, prompt: "Filter by Name")
      .safeAreaInset(edge: .top) {
        if model.files.count > 1 { typeFilter }
      }
      .safeAreaInset(edge: .bottom) { footer }
  }

  @ViewBuilder private var list: some View {
    if showsFullTree {
      List(selection: $selection) {
        commitSection
        ForEach(model.tree) { node in
          TreeRow(node: node, collapsed: $collapsedFolders, row: row)
        }
      }
    } else {
      List(selection: $selection) {
        commitSection
        ForEach(model.groups) { group in
          Section(model.title(for: group)) {
            ForEach(group.files) { file in row(file) }
          }
        }
      }
    }
  }

  private func row(_ file: SidebarFile) -> some View {
    FileRow(
      file: file, isUpdated: model.isUpdated(file.path), matchCount: matchCounts[file.path],
      showsViewed: model.showsViewedMarks,
      isViewed: model.isViewed(file), toggleViewed: { toggleViewed(file.path) }
    )
    .tag(file.path)
  }

  /// "All Changes", then each commit of a range, oldest first (see docs/ux.md, "Sidebar").
  @ViewBuilder private var commitSection: some View {
    if !commits.isEmpty {
      Section("Commits") {
        CommitRow(title: "All Changes", detail: "\(commits.count) \(commits.count == 1 ? "commit" : "commits")", isSelected: selectedCommit == nil) {
          selectCommit(nil)
        }
        ForEach(commits) { commit in
          CommitRow(
            title: commit.subject.isEmpty ? commit.id.short : commit.subject,
            detail: "\(commit.id.short) \u{00B7} \(commit.author)\(commit.isMerge ? " \u{00B7} merge" : "")",
            isSelected: selectedCommit == commit.id
          ) {
            selectCommit(commit.id)
          }
        }
      }
    }
  }

  /// Filters by file type: a menu of the types present, with their counts.
  private var typeFilter: some View {
    HStack {
      Menu {
        ForEach(model.types, id: \.type) { entry in
          Toggle(
            "\(entry.type) (\(entry.count))",
            isOn: Binding(get: { model.filterTypes.contains(entry.type) }, set: { _ in model.toggleType(entry.type) }))
        }
        Divider()
        Button("Show All Types") { model.filterTypes = [] }
          .disabled(model.filterTypes.isEmpty)
      } label: {
        Label(
          model.filterTypes.isEmpty ? "All Types" : model.filterTypes.sorted().joined(separator: ", "),
          systemImage: model.filterTypes.isEmpty
            ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
      }
      .menuStyle(.borderlessButton)
      .lineLimit(1)
      .truncationMode(.tail)
      .help("Show only files of chosen types")
      Spacer(minLength: 0)
    }
    .font(.caption)
    .padding(.horizontal, 12)
    .padding(.vertical, 4)
  }

  @ViewBuilder private var footer: some View {
      if content == .loaded && (!model.files.isEmpty || liveUpdatesProblem != nil) {
        VStack(alignment: .leading, spacing: 2) {
          if !model.files.isEmpty {
            Text(model.summary)
            if let filtered = model.filterSummary {
              HStack(alignment: .firstTextBaseline) {
                Text(filtered)
                Spacer(minLength: 4)
                Button("Clear Filter") { model.clearFilter() }
                  .buttonStyle(.link)
              }
            }
            if model.showsViewedMarks, model.viewedCount > 0 {
              Text("\(model.viewedCount) of \(model.files.count) viewed")
            }
          }
          switch reviewSummary {
          case let .drafts(count)?: Text(count == 1 ? "1 draft comment" : "\(count) draft comments")
          case let .problem(message)?: Label(message, systemImage: "exclamationmark.triangle")
          case nil: EmptyView()
          }
          switch lastSend {
          case let .pushed(round, session, approval, again)?:
            Label(
              Self.pushedText(
                round: round, session: session, state: deliveryState, agentWasBusy: agentWasBusy, approval: approval,
                again: again),
              systemImage: approval ? "checkmark.seal" : "paperplane")
          case let .copied(round, _, reason, approval, again)?:
            Label(
              Self.copiedText(round: round, explanation: reason.explanation, approval: approval, again: again),
              systemImage: "doc.on.clipboard")
          case let .approvedQuietly(round)?:
            Label("Round \(round) approved. Your agent was not told.", systemImage: "checkmark.seal")
          case let .markedReviewed(round)?:
            HStack(alignment: .firstTextBaseline) {
              Label(Self.markedReviewedText(round: round), systemImage: "flag")
              Spacer(minLength: 4)
              if let undoCheckpoint {
                Button("Undo", action: undoCheckpoint)
                  .buttonStyle(.link)
                  .help("Take back round \(round), so changes since start from the round before it")
              }
            }
          case let .checkpointUndone(round, removedReview)?:
            Label(Self.checkpointUndoneText(round: round, removedReview: removedReview), systemImage: "arrow.uturn.backward")
          case let .failed(message)?:
            Label(message, systemImage: "exclamationmark.triangle")
          case nil: EmptyView()
          }
          if let baseMove {
            Label(baseMove, systemImage: "arrow.triangle.branch")
          }
          if let liveUpdatesProblem {
            HStack(alignment: .firstTextBaseline) {
              Label(liveUpdatesProblem.message, systemImage: "exclamationmark.triangle")
              Spacer(minLength: 4)
              Button("Try Again", action: retryLiveUpdates)
                .buttonStyle(.link)
                .help("Reload the diff and start live updates again")
            }
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // Rows scroll under the footer, so it needs its own background.
        .background(.bar)
      }
  }
}

/// A row of the Commits section: a button, since the list's selection is the current file.
struct CommitRow: View {
  let title: String
  let detail: String
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
          .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
            .fontWeight(isSelected ? .semibold : .regular)
            .lineLimit(1)
            .truncationMode(.tail)
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        Spacer(minLength: 0)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .help(title)
  }
}

/// A folder of the full-depth tree, or a file in it.
struct TreeRow<Row: View>: View {
  let node: SidebarModel.Node
  @Binding var collapsed: Set<String>
  let row: (SidebarFile) -> Row

  var body: some View {
    if let file = node.file {
      row(file)
    } else {
      DisclosureGroup(
        isExpanded: Binding(
          get: { !collapsed.contains(node.id) },
          set: { isExpanded in
            if isExpanded { collapsed.remove(node.id) } else { collapsed.insert(node.id) }
          })
      ) {
        ForEach(node.children ?? []) { child in
          TreeRow(node: child, collapsed: $collapsed, row: row)
        }
      } label: {
        Label(node.name, systemImage: "folder")
      }
    }
  }
}

extension SidebarView {
  /// The footer after the review's base moved, because the branch moved onto newer upstream commits (issue #60).
  static func baseMoveText(_ moved: MovedBase) -> String {
    var text =
      "The branch moved onto \(moved.move.upstream) at \(moved.move.newFork.short), so the review's base moved to \(moved.commit.short) and the upstream's changes are left out."
    if !moved.conflicts.isEmpty {
      let files = ListFormatter.localizedString(byJoining: moved.conflicts)
      text += " \(files) still \(moved.conflicts.count == 1 ? "shows" : "show") them, since the agent and the upstream changed the same lines."
    }
    return text
  }

  /// The footer after Mark as Reviewed (issue #63).
  static func markedReviewedText(round: Int) -> String {
    "Round \(round) marked as reviewed. Nothing was sent, and changes since start here."
  }

  static func checkpointUndoneText(round: Int, removedReview: Bool = false) -> String {
    removedReview
      ? "Round \(round) was undone, and the review it had started was removed."
      : "Round \(round) was undone. Changes since start from the round before it."
  }

  static func pushedText(
    round: Int, session: String, state: WindowReviewModel.DeliveryState?, agentWasBusy: Bool = false,
    approval: Bool = false, again: Bool = false
  ) -> String {
    let text = pushedState(round: round, session: session, state: state, approval: approval, again: again)
    return agentWasBusy && state != .pickedUp ? text + " " + WindowReviewModel.busyNote : text
  }

  /// What the footer says after a prompt was copied.
  static func copiedText(round: Int, explanation: String, approval: Bool, again: Bool) -> String {
    let what = approval ? "message" : "prompt"
    let done =
      again
      ? "Round \(round)'s \(what) is on the clipboard again"
      : "Round \(round) \(approval ? "approved" : "sent"). The \(what) is on the clipboard"
    return "\(done): paste it into your agent's session. \(explanation)"
  }

  private static func pushedState(
    round: Int, session: String, state: WindowReviewModel.DeliveryState?, approval: Bool, again: Bool
  ) -> String {
    let sent =
      again
      ? "Round \(round)\(approval ? "'s approval" : "") sent again to \(session)."
      : approval ? "Round \(round) approved and sent to \(session)." : "Round \(round) sent to \(session)."
    // A round keeps its first pickup, so after Send Again the footer says it was sent again, not picked up.
    let state = again && state == .pickedUp ? .sent : state
    switch state {
    case .pickedUp?: return "Round \(round) was picked up by \(session)."
    case .waitingOnPermission?:
      return sent + " The session is waiting on a permission prompt, and reads the message once you answer it."
    case .sent?, nil: return sent
    }
  }
}

struct FileRow: View {
  let file: SidebarFile
  /// Whether the file changed in the last few seconds, which shows as a dot.
  var isUpdated = false
  /// How many search matches the file has, while a search is on.
  var matchCount: FileMatchCount?
  var showsViewed = false
  var isViewed = false
  var toggleViewed: () -> Void = {}

  var body: some View {
    HStack(spacing: 6) {
      Text(file.status.code)
        .font(.caption.monospaced().weight(.semibold))
        .foregroundStyle(.secondary)
        .frame(width: 14)
        .accessibilityLabel(file.status.accessibilityName)
      VStack(alignment: .leading, spacing: 1) {
        Text((file.path as NSString).lastPathComponent)
          .lineLimit(1)
          .truncationMode(.middle)
        if let detail = file.status.detail {
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer(minLength: 0)
      if let matchCount {
        // Matches on screen fill the badge. A file whose matches are all in collapsed lines gets an outline.
        let hiddenOnly = matchCount.shown == 0
        Text((hiddenOnly ? matchCount.hidden : matchCount.shown).formatted())
          .font(.caption2.monospacedDigit())
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(hiddenOnly ? AnyShapeStyle(.clear) : AnyShapeStyle(.quaternary), in: Capsule())
          .overlay { if hiddenOnly { Capsule().strokeBorder(.tertiary, lineWidth: 1) } }
          .foregroundStyle(hiddenOnly ? .secondary : .primary)
          .accessibilityLabel(matchCount.description)
          .help(matchCount.description)
      }
      // Monochrome, as chrome is: the signs carry the meaning.
      // Zero counts are left out, as the file headers leave them out.
      if let counts = file.counts, counts.added > 0 || counts.removed > 0 {
        Text([counts.added > 0 ? "+\(counts.added)" : nil, counts.removed > 0 ? "\u{2212}\(counts.removed)" : nil].compactMap { $0 }.joined(separator: " "))
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
          .accessibilityLabel("\(counts.added) added, \(counts.removed) removed")
      }
      if let kind = file.kind {
        Text(kind)
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      if isUpdated {
        Circle()
          .fill(.tint)
          .frame(width: 6, height: 6)
          .accessibilityLabel("Just updated")
          .help("Changed in the last few seconds")
          .transition(.opacity)
      }
      if file.status == .untracked {
        Text("Untracked")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(.quaternary, in: Capsule())
      }
      if showsViewed {
        Button(action: toggleViewed) {
          Image(systemName: isViewed ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isViewed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isViewed ? "Viewed" : "Not viewed")
        .accessibilityAddTraits(.isToggle)
        .help(isViewed ? "Mark as not viewed (⌥⌘V)" : "Mark as viewed (⌥⌘V)")
      }
    }
    .opacity(isViewed ? 0.7 : 1)
    .help(file.path)
    .animation(.default, value: isUpdated)
  }
}

extension ChangedFile.Status {
  var accessibilityName: String {
    switch self {
    case .added: "Added"
    case .modified: "Modified"
    case .deleted: "Deleted"
    case .renamed: "Renamed"
    case .copied: "Copied"
    case .typeChanged: "Type changed"
    case .unmerged: "Unmerged"
    case .untracked: "Added, untracked"
    }
  }

  var detail: String? {
    switch self {
    case let .renamed(from, _): "from \(from)"
    case let .copied(from, _): "copied from \(from)"
    default: nil
    }
  }
}

extension FileMatchCount: CustomStringConvertible {
  /// "6 matches", "6 matches, 2 hidden", or "2 matches in collapsed lines".
  var description: String {
    func matches(_ count: Int) -> String { count == 1 ? "1 match" : "\(count.formatted()) matches" }
    if shown == 0 { return matches(hidden) + " in collapsed lines" }
    return hidden == 0 ? matches(shown) : "\(matches(shown)), \(hidden.formatted()) hidden"
  }
}

/// The diff, or what stands in for it while loading or after a failure, under the find bar while a search
/// is on.
struct DiffDetailView: View {
  let model: ComparisonWindowModel
  /// Whether the search field is in the find bar, in a window too narrow for it in the toolbar. The bar then
  /// also shows while the field is asked for and nothing is typed yet.
  var searchInFindBar = false

  var body: some View {
    VStack(spacing: 0) {
      if model.searchSummary != nil || (searchInFindBar && model.isSearchFieldFocused) {
        FindBar(
          status: model.searchSummary, canStep: model.activeDiff?.canStepThroughMatches == true,
          previous: { model.activeDiff?.previousMatch() }, next: { model.activeDiff?.nextMatch() },
          done: { model.searchDone() }, hasField: searchInFindBar
        ) {
          if searchInFindBar {
            DiffSearchField(model: model)
              .frame(minWidth: 120, maxWidth: 220)
          }
        }
        Divider()
      }
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  @ViewBuilder private var content: some View {
    if let image = model.imageDiff {
      ImageDiffView(
        model: image, allowsComments: model.activeDiff?.allowsComments == true,
        comment: { model.imageCommentTapped() }, close: { model.imageDiffClosed() },
        fit: { model.imageDiff?.fitTapped() }, actualSize: { model.imageDiff?.actualSizeTapped() })
    } else if let commit = model.commitDiff {
      CommitView(model: commit, showAllChanges: { model.commitSelected(nil) })
    } else if let since = model.changesSince {
      ChangesSinceView(
        model: since, window: model, showWholeReview: { model.showWholeReview() }, tryAgain: { model.changesSinceTryAgain() },
        toggleUpstream: { model.changesSinceUpstreamToggled() })
    } else if let fallback = model.changesSinceFallback {
      // The review last showed the changes since a round, which cannot be shown now (issue #56).
      VStack(spacing: 0) {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Label(fallback, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Button("Dismiss") { model.changesSinceFallbackDismissed() }
            .help("Hide this note")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 10)
        .background(.background)
        .accessibilityElement(children: .contain)
        Divider()
        reviewDiff
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else {
      reviewDiff
    }
  }

  @ViewBuilder private var reviewDiff: some View {
    switch model.content {
    case .loading:
      ProgressView("Loading Diff…")
        .controlSize(.small)
    case .loaded:
      if let diff = model.diff, !diff.document.files.isEmpty {
        // The diff runs under the toolbar, which insets it and draws the scroll edge effect.
        DiffView(model: diff)
          .ignoresSafeArea(edges: .top)
      } else {
        ContentUnavailableView(
          "No Changes", systemImage: "checkmark.circle", description: Text(model.noChangesDescription))
      }
    case .unsupported:
      ContentUnavailableView(
        "Not Yet Supported",
        systemImage: "clock",
        description: Text("Diffraction cannot show this comparison yet. It arrives in a later milestone.")
      )
    case let .failed(message):
      ContentUnavailableView {
        Label("Could Not Load the Diff", systemImage: "exclamationmark.triangle")
      } description: {
        Text(message)
      } actions: {
        Button("Try Again") {
          Task { await model.reloadButtonTapped() }
        }
      }
    }
  }
}

struct InspectorPlaceholderView: View {
  var body: some View {
    ContentUnavailableView(
      "No Review",
      systemImage: "text.bubble",
      description: Text("Comments appear here once the diff has loaded.")
    )
  }
}

/// One commit of a range, with a banner that names it and goes back to all changes.
struct CommitView: View {
  let model: CommitDiffModel
  let showAllChanges: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text(model.commit.subject.isEmpty ? model.commit.id.short : model.commit.subject)
            .font(.headline)
            .lineLimit(2)
          Text(
            "\(model.commit.id.short) by \(model.commit.author), \(model.commit.date.formatted(date: .abbreviated, time: .shortened))\(model.commit.isMerge ? ". A merge, shown against its first parent." : "")"
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        Button("Show All Changes", action: showAllChanges)
          .help("Go back to the whole range (⌃⌘0)")
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .background(.background)
      .accessibilityElement(children: .contain)
      Divider()
      Group {
        if let problem = model.problem {
          ContentUnavailableView {
            Label("Could Not Load the Commit", systemImage: "exclamationmark.triangle")
          } description: {
            Text(problem)
          }
        } else if let diff = model.diff {
          if diff.document.files.isEmpty {
            ContentUnavailableView("Empty Commit", systemImage: "circle.dashed", description: Text("This commit changes no files."))
          } else {
            DiffView(model: diff)
          }
        } else {
          ProgressView("Loading Commit\u{2026}")
            .controlSize(.small)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

/// "Changes since my review": what changed after the latest round was sent, with a banner that says which
/// round and what to keep in mind (see docs/agentic-features.md, "Changes since my review").
struct ChangesSinceView: View {
  let model: ChangesSinceModel
  /// The window, for the title's menu.
  let window: ComparisonWindowModel
  let showWholeReview: () -> Void
  let tryAgain: () -> Void
  var toggleUpstream: () -> Void = {}

  var body: some View {
    VStack(spacing: 0) {
      banner
      Divider()
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private var banner: some View {
    HStack(alignment: .top, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Menu {
          ChangesSinceMenuItems(model: window)
          Divider()
          Button("Mark as Reviewed") { Task { await window.markAsReviewedTapped() } }
            .disabled(window.review?.canMarkReviewed != true)
        } label: {
          HStack(spacing: 4) {
            Text(model.point.bannerTitle())
              .font(.headline)
              .lineLimit(1)
            Image(systemName: "chevron.down")
              .imageScale(.small)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .help("Choose the round or commit to show changes since")
        ForEach(model.notes, id: \.self) { note in
          Text(note)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      if model.isLoading && model.diff != nil {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Comparing again")
      }
      if let upstream = model.upstream, upstream.problem == nil {
        Button(model.showsUpstream ? "Hide Upstream Changes" : "Show Upstream Changes", action: toggleUpstream)
          .help(
            upstream.leftOut
              ? "Show the \(upstream.paths.count) files the upstream changed since \(model.point.name)"
              : "Leave out what the upstream changed, and show only the agent's changes")
      }
      if model.timedOut {
        Button("Try Again", action: tryAgain)
          .help("Compare with \(model.point.name) again")
      }
      Button("Show Whole Review", action: showWholeReview)
        .help("Go back to the review's whole diff")
    }
    // The file headers' margins, so the title starts where their badges do and the button ends where their
    // comment buttons do (issue #48).
    .padding(.leading, 10)
    .padding(.trailing, 8)
    .padding(.vertical, 10)
    .background(.background)
    .accessibilityElement(children: .contain)
  }

  /// What an empty diff means.
  private var unchangedDescription: String {
    guard let round = model.point.round else { return "The code is as it was in that commit." }
    return round.checkpoint
      ? "The code is as it was when you marked it reviewed." : "The code is as it was when you sent the review."
  }

  @ViewBuilder private var content: some View {
    if let problem = model.problem {
      ContentUnavailableView {
        Label("Cannot Compare", systemImage: "exclamationmark.triangle")
      } description: {
        Text(problem)
      }
    } else if let diff = model.diff {
      if diff.document.files.isEmpty {
        ContentUnavailableView(
          "No Changes Since \(model.point.titleName)", systemImage: "checkmark.circle",
          description: Text(unchangedDescription))
      } else {
        DiffView(model: diff)
      }
    } else if model.timedOut {
      // The banner says why, and offers Try Again and Show Whole Review.
      ContentUnavailableView(
        "Comparison Stopped", systemImage: "clock.badge.exclamationmark",
        description: Text("Comparing with \(model.point.name) took too long."))
    } else {
      ProgressView("Comparing…")
        .controlSize(.small)
    }
  }
}

/// A slim bar under the toolbar while a search is on: where the search is, previous and next, and Done
/// (see docs/ux.md, "Search").
struct FindBar<Field: View>: View {
  /// Where the search is, or nil before anything is typed.
  let status: String?
  let canStep: Bool
  let previous: () -> Void
  let next: () -> Void
  let done: () -> Void
  /// Whether the bar holds the search field, which has its own magnifying glass.
  var hasField = false
  /// The search field, in a window too narrow for it in the toolbar.
  @ViewBuilder let field: () -> Field

  var body: some View {
    HStack(spacing: 8) {
      if !hasField {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      field()
      Text(status ?? "")
        .font(.callout.monospacedDigit())
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 8)
      ControlGroup {
        Button("Previous Match", systemImage: "chevron.up", action: previous)
          .help("Previous match (\u{21E7}\u{2318}G)")
        Button("Next Match", systemImage: "chevron.down", action: next)
          .help("Next match (\u{2318}G)")
      }
      .labelStyle(.iconOnly)
      .fixedSize()
      .disabled(!canStep)
      Button("Done", action: done)
        .help("End the search")
    }
    .controlSize(.small)
    .padding(.horizontal, 12)
    .padding(.vertical, 5)
    .background(.bar)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Search")
  }
}

/// Send to Agent, or Approve when there is no feedback to send (issues #35 and #37).
///
/// ``ReviewActionsCapsule`` draws its tint, and only while it is enabled, so a disabled button, such as while a
/// send is in flight, never looks ready to press.
struct PrimaryReviewButton: View {
  let review: WindowReviewModel?
  let canApprove: Bool
  let action: () -> Void

  var isApprove: Bool { review?.hasFeedback != true }
  var isEnabled: Bool { isApprove ? canApprove : review?.canSend == true }
  /// Sent, and the agent has not finished: nothing new to send (issue #46).
  var isWaiting: Bool { !isApprove && review?.isWaitingForAgent == true }
  /// The threads the agent answered and left open, while nothing else is with it: the user's turn.
  var answered: [String] {
    guard !isApprove, !isWaiting else { return [] }
    return review?.threadsAnsweredByAgent.map(\.description) ?? []
  }

  /// The button's help, which says what to do while it is disabled.
  var help: String {
    if isApprove {
      return "Approve the changes: records a round with nothing more to do and tells your agent, or copies the message"
    }
    if isWaiting {
      return "Sent, and waiting for the agent. Comment, reply, or reopen a thread to send more. Review › Send Again repeats the last prompt."
    }
    if let review, !review.canSend, !review.agentQuestions.isEmpty {
      return "Reply to the agent’s comment to send feedback, or resolve it."
    }
    if !answered.isEmpty {
      let threads = WindowReviewModel.list(answered)
      return "The agent replied in \(threads) and left \(answered.count == 1 ? "it" : "them") open. Reply to send more, or resolve \(answered.count == 1 ? "it" : "them")."
    }
    return "Send the review: pushes a prompt that points your agent at it, or copies it"
  }

  var body: some View {
    PrimaryReviewButtonFace(isApprove: isApprove, isEnabled: isEnabled, help: help, action: action)
  }
}

/// The ▾ beside Send to Agent and Approve: the review actions that are otherwise only in the Review menu
/// (issue #63). It works whatever the button says, and while Send waits for the agent.
struct ReviewActionsMenu: View {
  let model: ComparisonWindowModel

  var body: some View {
    let review = model.review
    let approves = review?.hasFeedback != true
    Menu {
      Button("Send Again") { Task { await model.sendAgainTapped() } }
        .disabled(review?.canSendAgain != true)
      if !approves, model.canApprove {
        Button("Approve With Note") { Task { await model.approveTapped() } }
      }
      Button("Approve Without Notifying") { Task { await model.approveTapped(notifies: false) } }
        .disabled(!model.canApprove)
      Divider()
      Button("Mark as Reviewed") { Task { await model.markAsReviewedTapped() } }
        .disabled(review?.canMarkReviewed != true)
      if review?.undoableCheckpoint != nil {
        Button("Undo Mark as Reviewed") { Task { await model.undoMarkAsReviewedTapped() } }
      }
    } label: {
      Image(systemName: "chevron.down")
        .imageScale(.small)
        .modifier(DimmedInInactiveWindow())
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: ReviewActionsCapsuleMetrics.height)
        .contentShape(.rect)
    }
    .menuIndicator(.hidden)
    .menuStyle(.button)
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(review == nil)
    .help("More review actions: Send Again, Approve With Note, Approve Without Notifying, and Mark as Reviewed")
    .accessibilityLabel("More review actions")
  }
}

/// The one glass capsule behind Send to Agent, or Approve, and its ▾. It is tinted while the button can be
/// pressed (issue #57).
///
/// A toolbar draws a bordered button's bezel and tint in the item's shared background, which this item hides to
/// stay out of its neighbour's capsule. `.borderedProminent` therefore showed a bare label, and `.glassProminent`
/// gives a menu no glass, so the capsule is drawn here. Only its tint changes, so its width does not (issue #48).
struct ReviewActionsCapsule<Content: View>: View {
  let isProminent: Bool
  @ViewBuilder let content: Content
  @Environment(\.appearsActive) private var appearsActive

  var body: some View {
    // An inactive window's controls lose their tint.
    let isTinted = isProminent && appearsActive
    HStack(spacing: 0) { content }
      .foregroundStyle(ReviewActionsLabelStyle(isTinted: isTinted))
      .glassEffect(isTinted ? .regular.tint(.accentColor) : .regular, in: .capsule)
  }
}

/// The labels' colour in ``ReviewActionsCapsule``: black or white on the tint, whichever reads on the user's accent
/// colour.
struct ReviewActionsLabelStyle: ShapeStyle {
  let isTinted: Bool

  func resolve(in environment: EnvironmentValues) -> Color {
    guard isTinted else { return .primary }
    return Self.isBlack(on: Color.accentColor.resolve(in: environment)) ? .black : .white
  }

  static func isBlack(on accent: Color.Resolved) -> Bool {
    0.2126 * accent.linearRed + 0.7152 * accent.linearGreen + 0.0722 * accent.linearBlue > 0.55
  }
}

/// Dims an enabled control's label in an inactive window. A disabled control is already dimmed.
struct DimmedInInactiveWindow: ViewModifier {
  @Environment(\.appearsActive) private var appearsActive
  @Environment(\.isEnabled) private var isEnabled

  func body(content: Content) -> some View {
    content.opacity(isEnabled && !appearsActive ? 0.5 : 1)
  }
}

enum ReviewActionsCapsuleMetrics {
  /// The height of the toolbar's other capsules.
  static let height: CGFloat = 36
}

/// How the toolbar's prominent button looks, apart from the review that decides it.
struct PrimaryReviewButtonFace: View {
  let isApprove: Bool
  let isEnabled: Bool
  var help = ""
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      // Both labels take space, so switching between them never changes the button's width.
      ZStack {
        Label("Send to Agent", systemImage: "paperplane").hidden()
        Label("Approve", systemImage: "checkmark.seal").hidden()
        Label(isApprove ? "Approve" : "Send to Agent", systemImage: isApprove ? "checkmark.seal" : "paperplane")
      }
      .labelStyle(.titleAndIcon)
      .modifier(DimmedInInactiveWindow())
      .padding(.leading, 14)
      .padding(.trailing, 4)
      .frame(height: ReviewActionsCapsuleMetrics.height)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!isEnabled)
    .help(help)
  }
}

/// Where Send to Agent goes: the review's session, "Any Session Here", or "Copy Prompt". It opens the sheet that
/// changes it.
///
/// It is always as wide as "Any Session Here", so a session's name, however long, never changes the
/// toolbar's layout (issues #47 and #48). A longer name is shortened in the middle, and the whole name is in
/// the help and in the inspector.
struct SessionButton: View {
  let name: String
  /// The agent of the session Send goes to, when one is chosen.
  var agent: AgentKind?
  var isEnabled = true
  /// False in a window too narrow for the search field, where the button is its icon alone, so Send to Agent
  /// and the inspector toggle stay out of the overflow menu. It changes only with the window's width.
  var showsTitle = true
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label {
        // The hidden title sets the width; the name is drawn over it, shortened to fit.
        Text("Any Session Here")
          .hidden()
          .overlay(alignment: .leading) {
            Text(name)
              .lineLimit(1)
              .truncationMode(.middle)
          }
      } icon: {
        Image(systemName: "terminal")
      }
      .labelStyle(TitleWhenShown(showsTitle: showsTitle))
    }
    .buttonStyle(.bordered)
    .disabled(!isEnabled)
    .help(help)
    .accessibilityLabel("Agent session: \(name)")
  }

  private var help: String {
    let target = agent.map { "\(name), a \($0.displayName) session" } ?? name
    return "Send to Agent pushes to \(target). Choose the agent session it pushes the review to."
  }
}

/// A label with its title and icon, or its icon alone, as one view either way.
struct TitleWhenShown: LabelStyle {
  let showsTitle: Bool

  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.icon
      if showsTitle { configuration.title }
    }
  }
}

/// Shows or hides the inspector.
struct InspectorToggle: View {
  let model: ComparisonWindowModel

  var body: some View {
    Button {
      model.inspectorButtonTapped()
    } label: {
      Label(model.isInspectorPresented ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing")
    }
    .help(model.isInspectorPresented ? "Hide the inspector" : "Show the inspector")
  }
}

extension View {
  /// Lets a pane of the split view take its size limits from its column alone, never from its content.
  ///
  /// A pane's hosting view reports its content's smallest and largest size to the split view, and a change
  /// relayouts the whole window. When those limits followed the content, typing in the sidebar's filter, or
  /// choosing file types, changed them on every keystroke. A window whose limits change during its own
  /// constraint pass can loop until AppKit aborts, as in issue #47. Content narrower than its pane is clipped
  /// or truncates instead.
  func paneSizeFromColumnOnly() -> some View {
    frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
  }
}

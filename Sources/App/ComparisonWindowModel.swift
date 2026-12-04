import Dependencies
import DiffViewer
import Foundation
import Git
import Observation
import OSLog
import ReviewStore

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "refresh")

/// One file's search matches: on screen, and hidden in collapsed lines.
struct FileMatchCount: Hashable {
  var shown = 0
  var hidden = 0
}

@MainActor
@Observable
final class ComparisonWindowModel {
  enum Content: Equatable {
    case loading
    case loaded
    case unsupported(Comparison)
    case failed(String)
  }

  let repositoryPath: String
  let comparison: Comparison
  private(set) var repository: Repository?
  /// The worktree's HEAD as last read, by loading the window or by Go to Window.
  private(set) var head: Repository.Head?
  private(set) var content = Content.loading
  /// The diff on screen, once a document has loaded. A reload keeps it and gives it the new document.
  private(set) var diff: DiffViewModel?
  let sidebar = SidebarModel()
  /// The comparison's review, once the repository is known.
  private(set) var review: WindowReviewModel?
  var isInspectorPresented = false {
    didSet {
      // Closed from the note field, the inspector would leave the keys with nothing.
      if !isInspectorPresented { review?.note.leaveField() }
    }
  }
  /// What is wrong with live updates, if anything.
  private(set) var liveUpdatesProblem: LiveUpdatesProblem?
  /// "Changes since my review", while it is shown in place of the review's diff.
  private(set) var changesSince: ChangesSinceModel? {
    // A comparison nobody will see stops, and its images are not the review's.
    didSet {
      if oldValue !== changesSince {
        oldValue?.stop()
        imageDiff = nil
      }
    }
  }
  /// The commits a range spans, oldest first, for stepping through them. Empty for anything else.
  private(set) var commits: [CommitSummary] = []
  /// One commit of the range, while it is shown in place of the whole range.
  private(set) var commitDiff: CommitDiffModel? {
    // Another diff's images are not this one's.
    didSet { if oldValue !== commitDiff { imageDiff = nil } }
  }
  /// The image file shown in the image diff, in place of the diff it belongs to, while it shows (see
  /// docs/base-features.md, "Image diff").
  private(set) var imageDiff: ImageDiffModel?
  /// The image diff's mode the reader last picked, which the next image opens in, so stepping through
  /// snapshots keeps Difference or Split.
  private var imageMode: ImageDiffModel.Mode = .twoUp
  /// Whether the diff leaves out whitespace changes, as `git diff -w` does. The toolbar's toggle sets it.
  private(set) var ignoresWhitespace = false
  /// The search field's text. The active diff searches for it (see docs/ux.md, "Search").
  var searchText = "" {
    didSet {
      // The changes since may have no diff yet, while they are compared.
      changesSince?.searchText = searchText
      activeDiff?.search(searchText)
    }
  }
  /// Whether the search field has the keys, or has been asked to take them.
  var isSearchFieldFocused = false
  /// How many times ⌘F or `/` asked for the search field. Each request counts, even when the field is already
  /// thought to have the keys, so a field that lost them takes them again.
  private(set) var searchFocusRequests = 0

  /// Each file's matches by path, shown and hidden in collapsed lines, for the sidebar's rows, while a
  /// search is on.
  var searchMatchCounts: [String: FileMatchCount] {
    guard let diff = activeDiff, !diff.searchQuery.isEmpty else { return [:] }
    let files = diff.document.files
    var counts: [String: FileMatchCount] = [:]
    for (file, count) in diff.matchCountsByFile where files.indices.contains(file) {
      counts[files[file].path, default: FileMatchCount()].shown = count
    }
    for (file, count) in diff.hiddenMatchCountsByFile where files.indices.contains(file) {
      counts[files[file].path, default: FileMatchCount()].hidden = count
    }
    return counts
  }

  /// Where the search is, for the find bar, such as "3 of 120 in 8 files", while a search is on.
  var searchSummary: String? {
    guard let diff = activeDiff, !diff.searchQuery.isEmpty else { return nil }
    return diff.searchStatus
  }

  /// Done in the find bar: ends the search, with the keys back in the diff.
  func searchDone() {
    searchText = ""
    isSearchFieldFocused = false
    activeDiff?.focusDiff()
  }

  /// Puts the keys in the search field, as ⌘F and `/` do.
  func findRequested() {
    isSearchFieldFocused = true
    searchFocusRequests += 1
  }

  /// Return in the search field: the next match, with the keys back in the diff so `n` and `N` step.
  func searchSubmitted() {
    guard let diff = activeDiff else { return }
    diff.nextMatch()
    isSearchFieldFocused = false
    diff.focusDiff()
  }

  /// Side by side or unified, for the review's diff and the changes since a round alike.
  private(set) var layout: DiffDocument.Layout
  /// Generated files and lockfiles the reader chose to see in this window, by path.
  private(set) var shownGeneratedPaths: Set<String> = []
  /// Paths with line comments. Their generated files load in full too, so a repository's `.gitattributes`
  /// can never hide a comment or make it outdated.
  private(set) var lineCommentPaths: Set<String> = []

  /// Every generated file to load in full: the ones the reader showed, and the ones with line comments.
  private var effectiveShownGeneratedPaths: Set<String> { shownGeneratedPaths.union(lineCommentPaths) }

  /// Where the last layout chosen is remembered, so new windows open with it. Only views write it, so tests
  /// that drive the model never change the app's preference.
  nonisolated static let layoutDefaultsKey = "DiffLayout"

  nonisolated static var rememberedLayout: DiffDocument.Layout {
    UserDefaults.standard.string(forKey: layoutDefaultsKey) == "unified" ? .unified : .sideBySide
  }

  nonisolated static func rememberLayout(_ layout: DiffDocument.Layout) {
    UserDefaults.standard.set(layout == .unified ? "unified" : "sideBySide", forKey: layoutDefaultsKey)
  }

  enum LiveUpdatesProblem: Equatable {
    /// The refresher stopped for good, such as after the repository moved. The window retries on its own,
    /// and Try Again retries at once.
    case stopped(String)
    /// Several refreshes in a row failed, such as during a rebase. Updates resume when one succeeds.
    case failing(String)

    var message: String {
      switch self {
      case let .stopped(reason): "Live updates stopped. \(reason)"
      case let .failing(reason): "Live updates are failing. \(reason)"
      }
    }
  }

  /// Failed refreshes in a row before the sidebar says so. One failure is often a file caught mid-write.
  static let failuresBeforeNotice = 3
  /// How often a window whose live updates stopped checks whether the repository is back.
  static let retryInterval: Duration = .seconds(5)

  @ObservationIgnored @Dependency(\.git) var git
  @ObservationIgnored @Dependency(\.diff) var diffClient
  @ObservationIgnored @Dependency(\.refresh) var refreshClient
  @ObservationIgnored @Dependency(\.continuousClock) var clock
  @ObservationIgnored @Dependency(\.reviewStore) var storeConnection
  /// Created before the first document loads, so changes made during that load are not lost.
  @ObservationIgnored private var refresher: (any DocumentRefresher)?
  /// The refresh loop's wait on the refresher, cancelled when the refresher is replaced, so the old one's
  /// next job does not run and get refused.
  @ObservationIgnored private var refreshWait: Task<DocumentUpdate, any Error>?
  /// Counts replaced refreshers, so the loop can tell a cancelled wait from its own cancellation.
  @ObservationIgnored private var refreshersReplaced = 0
  /// Counts restarted waits, such as after the reader reveals lines.
  @ObservationIgnored private var waitsRestarted = 0
  /// The reload that follows replacing the refresher. The loop waits for it, so it asks the new refresher
  /// after the new document.
  @ObservationIgnored private var replacementReload: Task<Void, Never>?
  @ObservationIgnored private let documentLoaded: AsyncStream<Void>
  @ObservationIgnored private let documentLoadedContinuation: AsyncStream<Void>.Continuation
  @ObservationIgnored private let reviewCreated: AsyncStream<Void>
  @ObservationIgnored private let reviewCreatedContinuation: AsyncStream<Void>.Continuation

  /// How long the sidebar marks a file that just updated.
  static let updateMarkDuration: Duration = .seconds(8)

  init(repositoryPath: String, comparison: Comparison, layout: DiffDocument.Layout = .sideBySide) {
    self.repositoryPath = repositoryPath
    self.comparison = comparison
    self.layout = layout
    (documentLoaded, documentLoadedContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    (reviewCreated, reviewCreatedContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    sidebar.showsViewedMarks = true
  }

  var title: String {
    repository?.name ?? (repositoryPath as NSString).lastPathComponent
  }

  var subtitle: String {
    if let commitDiff {
      return "Commit \(commitDiff.commit.id.short) of \(comparison.title)"
    }
    if let changesSince {
      return "Changes since \(changesSince.point.name)"
    }
    switch comparison {
    case .workingTree:
      guard let repository else { return "Working Tree" }
      if let base = repository.pinnedBase { return "Working Tree against the review's base (\(base.short))" }
      return "Working Tree against HEAD (\(repository.head.displayName))"
    default:
      return comparison.title
    }
  }

  /// What an empty diff means for this comparison.
  var noChangesDescription: String {
    switch comparison {
    case .workingTree: "The working tree matches HEAD."
    case .staged: "Nothing is staged."
    case .revision, .pullRequest: "Both sides of this comparison match."
    }
  }

  func headRead(_ head: Repository.Head) {
    self.head = head
  }

  func matches(path: String, comparison: Comparison) -> Bool {
    guard comparison == self.comparison else { return false }
    return path == repositoryPath || path == repository?.topLevel
  }

  /// Loads the document, then keeps it and the review current until the window's task is cancelled.
  func task() async {
    await load()
    await withDiscardingTaskGroup { group in
      group.addTask { await self.refreshLoop() }
      group.addTask { await self.observeReview() }
    }
  }

  /// Observes the review's threads once the repository is known. If the store cannot be read, it tries
  /// again every ``retryInterval``.
  private func observeReview() async {
    while !Task.isCancelled {
      guard let review else {
        for await _ in reviewCreated { break }
        continue
      }
      await review.observe()
      try? await clock.sleep(for: Self.retryInterval)
    }
  }

  func reloadButtonTapped() async {
    await load()
  }

  func inspectorButtonTapped() {
    isInspectorPresented.toggle()
  }

  /// Why the review takes no comments now, or nil if it does, for the inspector's note field and Review › Comment
  /// on Review. A review comment belongs to the review, so the changes since a round take one even as they load.
  var noteRestriction: String? {
    guard diff != nil else { return "You can comment once the diff has loaded." }
    let policy = commitDiff == nil ? activeDiff?.commentPolicy : CommitDiffModel.commentPolicy
    if case let .nothing(reason)? = policy { return reason }
    return nil
  }

  // MARK: Changes since my review

  /// Whether a round has been sent, so there is something to compare with.
  var canShowChangesSince: Bool { review?.rounds.isEmpty == false && diff != nil }

  /// The diff the window shows now: the changes since the latest round, or the review's diff.
  var activeDiff: DiffViewModel? { commitDiff.map(\.diff) ?? changesSince.map(\.diff) ?? diff }

  /// The sidebar the window shows now.
  var activeSidebar: SidebarModel { commitDiff?.sidebar ?? changesSince?.sidebar ?? sidebar }

  /// Shows the changes since the latest round in place of the review's diff, or goes back to the review. The
  /// review remembers which, so its next window opens the same way (issue #56).
  func changesSinceToggled() {
    if changesSince != nil {
      changesSince = nil
      review?.rememberShowsChangesSince(false)
    } else {
      showChangesSince()
    }
    activeDiff?.search(searchText)
  }

  func showChangesSince() {
    guard presentChangesSince(restoring: false) else { return }
    review?.rememberShowsChangesSince(true)
  }

  /// Why the window opened on the whole review although it last showed the changes since a round, for the
  /// banner above the diff. Nil when there is nothing to say.
  private(set) var changesSinceFallback: String?
  /// Whether the remembered choice has been applied, which happens once per window.
  @ObservationIgnored private var hasRestoredChangesSince = false

  /// Opens on the changes since the latest round if the review last showed them, once the diff and the review
  /// have both loaded (issue #56). A review with no rounds has nothing to compare with, so it stays on the whole
  /// review; a round with no snapshot does too, and the banner says why.
  func restoreChangesSinceIfRemembered() {
    guard !hasRestoredChangesSince, content == .loaded, diff != nil, let review, review.hasLoaded else { return }
    hasRestoredChangesSince = true
    guard review.showsChangesSince, changesSince == nil, commitDiff == nil, let round = review.rounds.last else { return }
    guard round.snapshotTree != nil else {
      changesSinceFallback = "Opened on the whole review, because round \(round.number) did not record the diff, so there is nothing to compare with."
      return
    }
    presentChangesSince(restoring: true)
  }

  /// Puts the changes since the latest round on screen. Restoring, a comparison that cannot be shown goes back
  /// to the whole review and says why, but the review still remembers the choice.
  @discardableResult
  private func presentChangesSince(restoring: Bool) -> Bool {
    guard changesSince == nil, let review, let round = review.rounds.last else { return false }
    changesSinceFallback = nil
    let model = ChangesSinceModel(round: round, repositoryName: title)
    model.layout = layout
    model.searchText = searchText
    model.searchRequested = { [weak self] in self?.findRequested() }
    model.generatedFileShowRequested = { [weak self] path in
      guard let self else { return }
      Task { await self.generatedFileShown(path) }
    }
    model.imageShowRequested = { [weak self] path in self?.showImage(path) }
    // An image opened from the changes since follows each comparison, as one from the review's diff follows
    // each refresh.
    model.documentReplaced = { [weak self] in self?.imageDiffMayHaveChanged() }
    model.pointReplaced = { [weak self] in
      // An image of a commit step is not from the changes since.
      if self?.commitDiff == nil { self?.imageDiff = nil }
    }
    if restoring {
      model.firstLoadProblem = { [weak self, weak model] problem in
        guard let self, let model, self.changesSince === model else { return }
        self.changesSince = nil
        self.changesSinceFallback = "Opened on the whole review, because the changes since round \(round.number) cannot be shown. \(problem)"
      }
    }
    changesSince = model
    model.reload(review: review)
    listChangesSinceCommits()
    return true
  }

  /// Hides the banner that says why the window opened on the whole review.
  func changesSinceFallbackDismissed() {
    changesSinceFallback = nil
  }

  /// Shows or leaves out the upstream changes in the changes since a round (issue #60).
  func changesSinceUpstreamToggled() {
    guard let changesSince, let review else { return }
    changesSince.upstreamToggled(review: review)
  }

  /// Compares again after a comparison was given up on for taking too long.
  func changesSinceTryAgain() {
    guard let changesSince, let review else { return }
    changesSince.tryAgain(review: review)
  }

  /// Goes back to the review's diff, as when the reader picks a thread to read. The review remembers it.
  func showWholeReview() {
    changesSince = nil
    review?.rememberShowsChangesSince(false)
    activeDiff?.search(searchText)
  }

  /// Compares again after the review's diff or its rounds change.
  private func changesSinceMayHaveChanged() {
    guard let changesSince, let review else { return }
    changesSince.reload(review: review)
    listChangesSinceCommits()
  }

  /// The Claude Code session that ran `diffraction` for this window, from a redeemed handoff token. The
  /// review is tied to it, so Send reaches that session (see docs/agentic-features.md, "Choosing the session").
  func sessionLaunched(_ session: SessionEnvironment) {
    if let review {
      review.sessionLaunched(session)
    } else {
      launchSession = session
    }
  }

  /// Kept until the review model exists, which needs the repository.
  @ObservationIgnored private var launchSession: SessionEnvironment?

  /// "Send to agent", from the toolbar or the Review menu. The round records HEAD as it is now, since the
  /// agent may have committed since the window last loaded.
  func sendToAgentTapped() async {
    guard await mayLeaveOutUnsavedComments(.send) else { return }
    await closeRound(.feedback)
  }

  /// Review › Send Again: the latest round's prompt again, with no new round (issue #46).
  func sendAgainTapped() async {
    guard await mayLeaveOutUnsavedComments(.sendAgain) else { return }
    await review?.sendAgain()
  }

  /// Approve: closes a round that asks for nothing more and tells the agent, or with `notifies` false, only
  /// records it (issue #37).
  func approveTapped(notifies: Bool = true) async {
    guard await mayLeaveOutUnsavedComments(.approve) else { return }
    await closeRound(.approval, notifies: notifies)
  }

  /// Mark as Reviewed: closes a checkpoint round, which tells the agent nothing, so changes since start from
  /// the code on screen now (issue #63). Drafts and open threads wait for the next send.
  func markAsReviewedTapped() async {
    guard review?.canMarkReviewed == true, await mayLeaveOutUnsavedComments(.markReviewed) else { return }
    await closeRound(.checkpoint)
  }

  /// Takes back the latest checkpoint, while nothing has happened since.
  func undoMarkAsReviewedTapped() async {
    await review?.undoMarkReviewed()
    changesSinceMayHaveChanged()
  }

  // MARK: Unsaved comments

  /// Asks whether to go ahead without the comments typed but not saved. The window shows it as a sheet;
  /// tests answer it themselves.
  @ObservationIgnored var confirmUnsavedComments: (UnsavedCommentsPrompt) async -> Bool = { prompt in
    await prompt.ask(on: nil)
  }
  /// The unsaved comments of other windows on the same review, from the window coordinator.
  @ObservationIgnored var otherWindowsUnsavedComments: (ReviewKey) -> [WindowReviewModel.UnsavedComment] = { _ in [] }
  /// True while the warning shows, so a second press does not ask twice.
  @ObservationIgnored private var isAskingAboutUnsavedComments = false

  /// Every comment typed into this window, or another on the same review, and not saved (issue #61).
  var unsavedComments: [WindowReviewModel.UnsavedComment] {
    guard let review else { return [] }
    return review.unsavedComments + otherWindowsUnsavedComments(review.key)
  }

  /// Whether a send or an approval may go ahead: there is nothing unsaved, or the reader chose to go ahead
  /// without it. Cancel takes the reader to the first unsaved comment.
  private func mayLeaveOutUnsavedComments(_ action: UnsavedCommentsPrompt.Action) async -> Bool {
    guard !isAskingAboutUnsavedComments else { return false }
    // Closing a window loses only its own text.
    let unsaved = action == .close ? review?.unsavedComments ?? [] : unsavedComments
    guard !unsaved.isEmpty else { return true }
    isAskingAboutUnsavedComments = true
    defer { isAskingAboutUnsavedComments = false }
    let proceeds = await confirmUnsavedComments(UnsavedCommentsPrompt(action: action, comments: unsaved))
    if !proceeds { unsaved.first?.reveal() }
    return proceeds
  }

  /// Whether the window can close without asking: nothing typed in it would be lost.
  var canCloseWithoutAsking: Bool { review?.unsavedComments.isEmpty ?? true }

  /// Whether the window may close: the reader chose to lose the text it holds (issue #76).
  func mayClose() async -> Bool {
    await mayLeaveOutUnsavedComments(.close)
  }

  /// Whether Approve can be chosen: the review allows it, and its diff has loaded. With no review yet, the diff
  /// must have changes to approve. A started review can be approved with no changes left, such as after the
  /// agent reverts what was asked, since the user is the judge. The diff is observed here, so the toolbar
  /// follows it as it loads and refreshes.
  var canApprove: Bool {
    guard let review, review.canApprove, let diff else { return false }
    return review.review != nil || !diff.document.files.isEmpty
  }

  /// The toolbar's prominent action, and ⌥⌘S: Send to Agent when there is feedback, and Approve otherwise.
  func primaryReviewActionTapped() async {
    if review?.hasFeedback == true { await sendToAgentTapped() } else { await approveTapped() }
  }

  private func closeRound(_ kind: WindowReviewModel.RoundKind, notifies: Bool = true) async {
    let git = git
    let path = repositoryPath
    let refresher = refresher
    await review?.sendToAgent(
      kind, notifies: notifies,
      headCommit: { try? await Self.locateRepository(git, path).head.commit },
      unseenChanges: { await refresher?.unseenChanges() ?? UnseenChanges() })
    // A new round is what changes are now compared with.
    changesSinceMayHaveChanged()
  }

  /// The sidebar's selection: the file the reader is in.
  var selectedFilePath: String? {
    guard let diff = activeDiff, let index = diff.currentFileIndex, diff.document.files.indices.contains(index) else {
      return nil
    }
    return diff.document.files[index].path
  }

  /// Choosing a file in the sidebar scrolls the diff to it.
  func sidebarFileSelected(_ path: String?) {
    guard let path, let diff = activeDiff, let index = diff.document.files.firstIndex(where: { $0.path == path }) else {
      return
    }
    // An image opens in the image diff; any other file goes back to the diff, at that file.
    if diff.document.files[index].imageFormat != nil {
      showImage(path)
      return
    }
    imageDiff = nil
    diff.fileSelected(index)
  }

  // MARK: Image diff

  /// Shows an image file of the diff on screen in the image diff: the review's, the changes since a round, or
  /// a commit's.
  func showImage(_ path: String) {
    guard let diff = activeDiff, let file = diff.document.files.first(where: { $0.path == path }),
      file.imageFormat != nil
    else { return }
    if let imageDiff, imageDiff.path == path {
      imageDiff.update(file: file, comparison: diff.document.comparison, repository: diff.repository)
      return
    }
    let model = ImageDiffModel(
      file: file, comparison: diff.document.comparison, repository: diff.repository, mode: imageMode)
    model.modeChosen = { [weak self] mode in self?.imageMode = mode }
    imageDiff = model
  }

  /// Goes back from the image diff to the diff, at the image's file.
  func imageDiffClosed() {
    guard let path = imageDiff?.path else { return }
    imageDiff = nil
    if let diff = activeDiff, let index = diff.document.files.firstIndex(where: { $0.path == path }) {
      diff.fileSelected(index)
    }
  }

  /// Starts a comment on the image's file, which images take only as a whole (see docs/base-features.md,
  /// "Image diff"). The diff shows it below the file's header.
  func imageCommentTapped() {
    guard let path = imageDiff?.path, let diff = activeDiff,
      let index = diff.document.files.firstIndex(where: { $0.path == path })
    else { return }
    imageDiff = nil
    diff.commentOnFile(index)
  }

  /// Follows a refresh: the image file's new versions load, and a file that left the diff closes the view.
  private func imageDiffMayHaveChanged() {
    guard let imageDiff, let diff = activeDiff else { return }
    guard let file = diff.document.files.first(where: { $0.path == imageDiff.path }), file.imageFormat != nil else {
      self.imageDiff = nil
      return
    }
    imageDiff.update(file: file, comparison: diff.document.comparison, repository: diff.repository)
  }

  /// Loads the document once. ``task()`` also keeps it current.
  func load() async {
    if repository == nil { content = .loading }
    do {
      var repository = try await Self.locateRepository(git, repositoryPath)
      head = repository.head
      let key = ReviewKey(repository: repository, comparison: comparison)
      if review?.key != key {
        let review = WindowReviewModel(key: key)
        if let launchSession {
          review.sessionLaunched(launchSession)
          self.launchSession = nil
        }
        review.showNoteField = { [weak self] in
          guard let self else { return }
          // The field is off while a commit shows, so an unsaved note is reached by leaving the commit.
          if commitDiff != nil { commitSelected(nil) }
          isInspectorPresented = true
        }
        review.focusDiffOnScreen = { [weak self] in self?.activeDiff?.focusDiff() }
        review.baseChanged = { [weak self] base in
          guard let self else { return }
          Task { await self.pin(base) }
        }
        review.lineCommentPathsChanged = { [weak self] paths in
          guard let self else { return }
          Task { await self.lineCommentPathsChanged(paths) }
        }
        review.snapshotApplied = { [weak self] in
          self?.restoreChangesSinceIfRemembered()
          self?.changesSinceRoundsMayHaveChanged()
          // The review's base is known once the store answers, so the check waits for it too (issue #60).
          self?.checkBaseMoved()
        }
        self.review = review
        reviewCreatedContinuation.yield()
        loadViewedMarks(key)
      }
      // A review pins its base, so an agent's commit changes nothing on screen.
      if Self.followsHEAD(comparison) {
        if let pinned = self.repository?.pinnedBase {
          repository.pinnedBase = pinned
        } else {
          repository.pinnedBase = await review?.pinnedBase()
        }
        // A base replayed after a rebase is read from the review's folder (issue #60).
        repository.objectDirectories = await review?.objectFolders(holding: repository.pinnedBase) ?? []
      }
      repository.ignoresWhitespace = ignoresWhitespace
      repository.shownGeneratedPaths = effectiveShownGeneratedPaths
      // The images in Git LFS the review's rounds kept, for commit steps and the changes since a round.
      repository.lfsObjectDirectories = await review?.lfsFolders() ?? []
      self.repository = repository
      if refresher == nil {
        refresher = refreshClient.refresher(repository, comparison)
        // A new refresher, after one stopped, means live updates are back.
        if case .stopped = liveUpdatesProblem { liveUpdatesProblem = nil }
      }
      // A later document follows the one on screen, so generations and row ids never repeat in a window.
      let document = try await Self.loadDocument(diffClient, repository, comparison, following: diff?.document)
      if let diff, diff.repository.topLevel == repository.topLevel,
        diff.document.comparison.comparison == document.comparison.comparison
      {
        diff.replaceDocument(document, repository: repository)
        review?.documentDidChange()
        changesSinceMayHaveChanged()
      } else {
        diff = DiffViewModel(document: document.laidOut(layout).document, repository: repository)
        diff?.documentChangedOnScreen = { [weak self] in self?.restartRefreshWait() }
        diff?.searchRequested = { [weak self] in self?.findRequested() }
        diff?.generatedFileShowRequested = { [weak self] path in
          guard let self else { return }
          Task { await self.generatedFileShown(path) }
        }
        diff?.imageShowRequested = { [weak self] path in self?.showImage(path) }
        diff?.search(searchText)
      }
      if let diff { review?.attach(to: diff) }
      sidebar.repositoryName = repository.name
      sidebar.update(from: document)
      content = .loaded
      restoreChangesSinceIfRemembered()
      checkBaseMoved()
      loadCommits(of: document)
      documentLoadedContinuation.yield()
    } catch let GitError.unsupportedComparison(comparison) {
      content = .unsupported(comparison)
    } catch {
      content = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }
  }

  /// Asks the refresher for the next document after the one on screen, applies it, and asks again.
  ///
  /// It waits for a first document if none has loaded. A failed job is logged and the loop waits for the
  /// next change, as the refresh contract says; after several failures in a row the sidebar says so. A
  /// refresher that stops for good is replaced: the window checks every ``retryInterval`` whether the
  /// repository is back, and Try Again or Reload starts again at once. The loop ends when its task is
  /// cancelled.
  private func refreshLoop() async {
    var failures = 0
    while !Task.isCancelled {
      guard let refresher, let diff else {
        if case .stopped = liveUpdatesProblem {
          try? await clock.sleep(for: Self.retryInterval)
          if !Task.isCancelled, self.refresher == nil, (try? await Self.locateRepository(git, repositoryPath)) != nil {
            await load()
          }
        } else {
          for await _ in documentLoaded { break }
        }
        continue
      }
      let previous = diff.document
      let replaced = refreshersReplaced
      let restarted = waitsRestarted
      do {
        let wait = Task { try await Self.next(refresher, after: previous) }
        refreshWait = wait
        let update = try await withTaskCancellationHandler {
          try await wait.value
        } onCancel: {
          wait.cancel()
        }
        // A refresher replaced while its job ran built this from the old settings.
        guard refreshersReplaced == replaced else {
          await replacementReload?.value
          continue
        }
        let received = ContinuousClock.now
        await diff.prefetch(for: update)
        // A drag keeps its anchor as a row of the document on screen, so the swap waits for the mouse.
        await diff.waitForMouseUp()
        let prefetched = ContinuousClock.now
        if diff.apply(update) {
          failures = 0
          if case .failing = liveUpdatesProblem { liveUpdatesProblem = nil }
          documentDidRefresh(update, from: previous)
          review?.documentDidChange()
          checkBaseMoved()
          imageDiffMayHaveChanged()
          changesSinceMayHaveChanged()
          logger.info(
            "Applied generation \(update.document.generation): prefetch \((prefetched - received).milliseconds) ms, apply \((ContinuousClock.now - prefetched).milliseconds) ms, \(update.document.rows.count) rows")
        } else {
          // The document on screen changed during the job, such as when the reader showed hidden lines.
          // The job's changes are on disk, so a reload shows them rather than waiting for the next change.
          logger.info("Refused a refresh from generation \(update.mapping.fromGeneration); showing \(diff.document.generation), reloading")
          let shown = diff.document
          await load()
          documentDidReload(from: shown)
        }
      } catch is CancellationError {
        // Only the wait was cancelled, because the refresher was replaced: wait on the new one.
        if !Task.isCancelled, refreshersReplaced != replaced {
          await replacementReload?.value
          continue
        }
        // The document on screen changed without a change on disk: ask again after it.
        if !Task.isCancelled, waitsRestarted != restarted { continue }
        return
      } catch let error as RefreshError {
        logger.error("Live updates stopped: \(String(describing: error), privacy: .public)")
        liveUpdatesProblem = .stopped(error.localizedDescription)
        self.refresher = nil
      } catch {
        failures += 1
        logger.error("A refresh failed (\(failures) in a row): \(error.localizedDescription, privacy: .public)")
        if failures >= Self.failuresBeforeNotice {
          liveUpdatesProblem = .failing((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
      }
    }
  }

  /// The base-move check running now, and whether another should follow it.
  @ObservationIgnored private var baseMoveCheck: Task<Void, Never>?
  @ObservationIgnored private var needsAnotherBaseMoveCheck = false
  /// HEAD when the base was last checked. A rebase or merge moves HEAD, so a refresh that leaves it is skipped.
  @ObservationIgnored private var headAtLastBaseMoveCheck: String?

  /// Moves the review's base if the agent rebased onto, or merged, newer upstream commits (issue #60). Only one
  /// check runs at a time, and only when HEAD moved since the last.
  func checkBaseMoved() {
    guard Self.followsHEAD(comparison), review?.review != nil, repository?.pinnedBase != nil else { return }
    guard baseMoveCheck == nil else {
      needsAnotherBaseMoveCheck = true
      return
    }
    needsAnotherBaseMoveCheck = false
    let git = git
    let path = repositoryPath
    baseMoveCheck = Task {
      defer {
        baseMoveCheck = nil
        if needsAnotherBaseMoveCheck { checkBaseMoved() }
      }
      guard let located = try? await Self.locateRepository(git, path), let head = located.head.commit,
        head != headAtLastBaseMoveCheck, let repository
      else { return }
      headAtLastBaseMoveCheck = head
      await review?.checkBaseMoved(in: repository)
    }
  }

  /// Whether a comparison's base is HEAD, which moves. A review pins it instead.
  static func followsHEAD(_ comparison: Comparison) -> Bool {
    comparison == .workingTree || comparison == .staged
  }

  /// Compares against a review's pinned base from now on: the documents, and the refresher, which is
  /// replaced so that its next job uses the pin. The window then reloads.
  func pin(_ base: ObjectID?) async {
    guard Self.followsHEAD(comparison), var repository, repository.pinnedBase != base else { return }
    repository.pinnedBase = base
    repository.objectDirectories = await review?.objectFolders(holding: base) ?? []
    self.repository = repository
    await replaceRefresherAndReload(refreshClient.refresher(repository, comparison))
  }

  // MARK: Viewed marks

  /// Reads the comparison's viewed marks. If the store cannot be read, marks still work for this window.
  private func loadViewedMarks(_ key: ReviewKey) {
    let connection = storeConnection
    viewedMarksLoad = Task { [weak self] in
      do {
        let versions = try await Self.viewedFiles(connection, key)
        guard let self else { return }
        // Marks made or cleared while the store was being read win.
        for (path, version) in versions where !self.viewedToggledPaths.contains(path) {
          self.sidebar.viewedVersions[path] = version
        }
      } catch {
        logger.error("Could not read viewed marks: \(String(describing: error), privacy: .public)")
      }
    }
  }

  /// Marks a file viewed at its version now, or clears its mark. The mark resets when the file changes.
  /// Returns the task that saves it, for tests.
  @discardableResult
  func viewedToggled(_ path: String) -> Task<Void, Never>? {
    guard let file = sidebar.files.first(where: { $0.path == path }), let review else { return nil }
    let version: String? = sidebar.isViewed(file) ? nil : file.version
    sidebar.viewedVersions[path] = version
    viewedToggledPaths.insert(path)
    let connection = storeConnection
    let key = review.key
    // Saves run in order, so a quick mark and unmark leave the store as the window shows it.
    let previous = viewedSave
    let save = Task {
      await previous?.value
      do {
        try await Self.setViewed(connection, path: path, version: version, key: key)
      } catch {
        logger.error("Could not save a viewed mark: \(String(describing: error), privacy: .public)")
      }
    }
    viewedSave = save
    return save
  }

  @ObservationIgnored private var viewedSave: Task<Void, Never>?
  /// Paths marked or cleared in this window, whose marks the store's first read does not overwrite.
  @ObservationIgnored private var viewedToggledPaths: Set<String> = []

  /// The task reading the comparison's viewed marks, for tests.
  @ObservationIgnored private(set) var viewedMarksLoad: Task<Void, Never>?

  /// The current file, for **Mark as Viewed**, in the review's diff only.
  var viewedTarget: String? { changesSince == nil ? selectedFilePath : nil }

  @concurrent
  nonisolated private static func viewedFiles(_ connection: ReviewStoreConnection, _ key: ReviewKey) async throws
    -> [String: String]
  {
    try await connection.store().viewedFiles(for: key)
  }

  @concurrent
  nonisolated private static func setViewed(
    _ connection: ReviewStoreConnection, path: String, version: String?, key: ReviewKey
  ) async throws {
    try await connection.store().setViewed(path: path, version: version, for: key)
  }

  // MARK: Commits

  /// Lists the range's commits, off the main actor. A range whose commits cannot be listed simply has none.
  private func loadCommits(of document: DiffDocument) {
    guard case .revision = comparison, let repository else { return }
    let git = git
    let resolved = document.comparison
    Task { [weak self] in
      do {
        let commits = try await Self.commits(git, repository, resolved)
        guard let self else { return }
        self.commits = commits
        // A commit that left the range, such as after a rebase, goes back to all changes.
        if let shown = self.commitDiff, !commits.contains(where: { $0.id == shown.commit.id }) { self.commitDiff = nil }
      } catch {
        logger.error("Could not list commits: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  @concurrent
  nonisolated private static func commits(_ git: GitClient, _ repository: Repository, _ comparison: ResolvedComparison)
    async throws -> [CommitSummary]
  {
    try await git.commits(repository, comparison)
  }

  /// Shows one commit of the range, or with nil, all of its changes again.
  func commitSelected(_ id: ObjectID?) {
    guard let id, let commit = commits.first(where: { $0.id == id }), let repository else {
      commitDiff = nil
      activeDiff?.search(searchText)
      return
    }
    guard commitDiff?.commit.id != id else { return }
    let model = CommitDiffModel(commit: commit, repositoryName: title)
    commitDiff = model
    let layout = layout
    let searchText = searchText
    Task {
      await model.load(repository: repository, layout: layout, searchText: searchText) { [weak self] diff in
        diff.searchRequested = { [weak self] in self?.findRequested() }
        diff.generatedFileShowRequested = { [weak self] path in
          guard let self else { return }
          Task { await self.generatedFileShown(path) }
        }
        diff.imageShowRequested = { [weak self] path in self?.showImage(path) }
      }
    }
  }

  /// Where the reader is in the range: 0 for all changes, then each commit from the oldest.
  private var commitPosition: Int {
    commitDiff.flatMap { shown in commits.firstIndex { $0.id == shown.commit.id }.map { $0 + 1 } } ?? 0
  }

  var canGoToNextCommit: Bool { !commits.isEmpty && commitPosition < commits.count }
  var canGoToPreviousCommit: Bool { commitPosition > 0 }

  /// The next commit, from all changes to the oldest commit and on to the newest.
  func nextCommit() {
    guard canGoToNextCommit else { return }
    commitSelected(commits[commitPosition].id)
  }

  /// The previous commit, and from the oldest commit, all changes again.
  func previousCommit() {
    guard canGoToPreviousCommit else { return }
    commitSelected(commitPosition == 1 ? nil : commits[commitPosition - 2].id)
  }

  /// Shows the diff side by side or unified, keeping the reader's line in place.
  func layoutChosen(_ layout: DiffDocument.Layout) {
    self.layout = layout
    diff?.setLayout(layout)
    commitDiff?.diff?.setLayout(layout)
    changesSince?.layout = layout
    changesSince?.diff?.setLayout(layout)
  }

  /// Shows a collapsed generated file's diff, from its Show Diff button. The refresher is replaced so its
  /// jobs show it too, and the window reloads, keeping the reader's place, as does a commit's diff on screen.
  func generatedFileShown(_ path: String) async {
    guard !shownGeneratedPaths.contains(path) else { return }
    shownGeneratedPaths.insert(path)
    await applyShownGeneratedPaths()
  }

  /// The review's line comments changed. A generated file that now has one, and is collapsed, is shown.
  func lineCommentPathsChanged(_ paths: Set<String>) async {
    let wasShown = effectiveShownGeneratedPaths
    lineCommentPaths = paths
    guard !effectiveShownGeneratedPaths.subtracting(wasShown).isEmpty else { return }
    let collapsed = Set(
      (diff?.document.files ?? []).filter { if case .generated = $0.content { true } else { false } }.map(\.path))
    // Before the first load, the load itself shows them.
    guard diff == nil || !collapsed.isDisjoint(with: paths) else { return }
    await applyShownGeneratedPaths()
  }

  private func applyShownGeneratedPaths() async {
    guard var repository else { return }
    repository.shownGeneratedPaths = effectiveShownGeneratedPaths
    self.repository = repository
    await replaceRefresherAndReload(refreshClient.refresher(repository, comparison))
    if let commitDiff { await commitDiff.reload(repository: repository) }
  }

  /// Shows or hides whitespace changes. The refresher is replaced so that its jobs agree, and the window
  /// reloads, keeping the reader's file and line and the lines they revealed.
  func whitespaceToggled() async {
    ignoresWhitespace.toggle()
    guard var repository else { return }
    repository.ignoresWhitespace = ignoresWhitespace
    self.repository = repository
    await replaceRefresherAndReload(refreshClient.refresher(repository, comparison))
  }

  /// Starts live updates again after they stopped, by reloading, which also catches up on changes.
  func liveUpdatesRetryTapped() async {
    await load()
  }

  /// Ends the refresh loop's wait, so it asks the refresher again after the document on screen. Pending
  /// changes stay pending, and a job cancelled part way runs again (see ``DocumentRefresher``).
  private func restartRefreshWait() {
    guard let refreshWait else { return }
    waitsRestarted += 1
    refreshWait.cancel()
    self.refreshWait = nil
  }

  /// Uses a new refresher from now on, ends the refresh loop's wait on the old one, and reloads. The loop
  /// waits for the reload, then asks the new refresher.
  private func replaceRefresherAndReload(_ new: any DocumentRefresher) async {
    refresher = new
    refreshersReplaced += 1
    refreshWait?.cancel()
    refreshWait = nil
    let reload = Task { await load() }
    replacementReload = reload
    await reload.value
  }

  /// Marks the files a reload changed, as a refresh would, when the reload stands in for a refused refresh.
  /// A reload has no row mapping, so a file changed if either side's blob, its status, or its rows differ.
  private func documentDidReload(from previous: DiffDocument) {
    guard let document = diff?.document else { return }
    let before = Dictionary(previous.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    let marked = document.files.filter { file in
      guard let old = before[file.path] else { return true }
      return old.old?.blob != file.old?.blob || old.new?.blob != file.new?.blob || old.status != file.status
        || old.content != file.content
    }.map(\.path)
    markUpdated(marked)
  }

  /// Updates the sidebar after a refresh: its files, and a mark on each file that changed.
  ///
  /// A file changed if it has a row the previous document did not, or if one of its previous rows changed
  /// or is gone, as when lines are only deleted.
  private func documentDidRefresh(_ update: DocumentUpdate, from previous: DiffDocument) {
    let document = update.document
    sidebar.update(from: document)
    var updated = Set<String>()
    for file in document.files where file.rows.contains(where: { document.rows[$0].id >= previous.nextRowID }) {
      updated.insert(file.path)
    }
    for (index, fate) in update.mapping.fates.enumerated() where index < previous.rows.count {
      if case .same = fate { continue }
      updated.insert(previous.files[previous.rows[index].fileIndex].path)
    }
    let present = Set(document.files.map(\.path))
    markUpdated(updated.filter(present.contains).sorted())
  }

  /// Marks files in the sidebar for ``updateMarkDuration``.
  private func markUpdated(_ marked: [String]) {
    guard !marked.isEmpty else { return }
    let marks = sidebar.markUpdated(marked)
    let clock = clock
    Task { [weak self] in
      try? await clock.sleep(for: Self.updateMarkDuration)
      self?.sidebar.clearUpdateMarks(marks)
    }
  }

  // With approachable concurrency, a client's nonisolated async closure runs on its caller's actor. These
  // keep git, parsing, and building off the main actor, whatever the client does.

  @concurrent
  nonisolated private static func locateRepository(_ git: GitClient, _ path: String) async throws -> Repository {
    try await git.locateRepository(path)
  }

  @concurrent
  nonisolated private static func loadDocument(
    _ client: DiffClient, _ repository: Repository, _ comparison: Comparison, following: DiffDocument?
  ) async throws -> DiffDocument {
    try await client.document(repository, comparison, following)
  }

  @concurrent
  nonisolated private static func next(_ refresher: any DocumentRefresher, after document: DiffDocument) async throws
    -> DocumentUpdate
  {
    try await refresher.next(after: document)
  }
}

extension Duration {
  /// Whole milliseconds, for logs.
  fileprivate var milliseconds: Int64 { components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000 }
}

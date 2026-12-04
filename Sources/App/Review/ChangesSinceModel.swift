import Dependencies
import DiffViewer
import Foundation
import Git
import Observation
import OSLog
import ReviewStore

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "changes-since")

/// "Changes since my review": the diff from the latest round's snapshot, or the point the reader chose, to the
/// code now, shown in place of the review's diff (see docs/agentic-features.md, "Changes since my review").
///
/// It follows the window's diff: each time the review's diff refreshes, or a round is sent, it compares again.
/// One comparison runs at a time, and changes that arrive meanwhile run one more when it finishes.
///
/// A comparison that takes longer than ``timeLimit`` is cancelled, and the banner offers Try Again (issue #62).
/// Until then it does not compare again by itself.
@MainActor
@Observable
final class ChangesSinceModel {
  /// What is compared from: the latest round, or the round or commit the reader chose (issue #74).
  private(set) var point: ChangesSincePoint
  /// Where the commit compared from stands on the branch. Nil for a round, and until it has been compared.
  private(set) var standing: CommitStanding?
  /// The branch's recent commits, newest first, for the banner's menu.
  private(set) var commits: [CommitSummary] = []
  @ObservationIgnored private var commitListing: Task<Void, Never>?
  /// Whether the sheet that takes a revision shows.
  var isEnteringRevision = false
  /// The diff since the point, once it has loaded.
  private(set) var diff: DiffViewModel?
  /// The window's layout, for the first diff. Later documents follow the one on screen.
  @ObservationIgnored var layout = DiffDocument.Layout.sideBySide
  /// The window's search, for the next diff made here. The window keeps it current.
  @ObservationIgnored var searchText = ""
  @ObservationIgnored var searchRequested: (() -> Void)?
  @ObservationIgnored var generatedFileShowRequested: ((String) -> Void)?
  @ObservationIgnored var imageShowRequested: ((String) -> Void)?
  /// Called each time a comparison lands with a new document, so an image shown from it follows.
  @ObservationIgnored var documentReplaced: (() -> Void)?
  /// Called when another point replaces this one, so an image shown from the old one closes.
  @ObservationIgnored var pointReplaced: (() -> Void)?
  /// The changed files, for the sidebar.
  let sidebar = SidebarModel()
  /// Paths that could not be compared, because one side's content was not kept.
  private(set) var notCompared: [String] = []
  /// Why the comparison could not be shown, if it could not.
  private(set) var problem: String?
  private(set) var isLoading = false
  /// Whether the last comparison ran past ``timeLimit`` and was given up on.
  private(set) var timedOut = false
  /// The upstream changes since the round, after the agent rebased onto or merged newer upstream commits, and
  /// whether they are left out (issue #60).
  private(set) var upstream: UpstreamChanges?
  /// Whether the reader asked to see the upstream changes, which are otherwise left out.
  private(set) var showsUpstream = false

  /// How long a comparison may take before it is given up on: 20 seconds. In development,
  /// `-DiffractionChangesSinceTimeLimit <seconds>` on the command line shortens it, to see the banner.
  static var timeLimit: Duration {
    let seconds = UserDefaults.standard.double(forKey: "DiffractionChangesSinceTimeLimit")
    return seconds > 0 ? .milliseconds(Int(seconds * 1000)) : .seconds(20)
  }

  /// The time limit in seconds, such as "20".
  private static var timeLimitText: String {
    let parts = timeLimit.components
    let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    return seconds.formatted(.number.precision(.fractionLength(0...2)))
  }

  @ObservationIgnored private var needsAnotherLoad = false
  /// Called once, if the first comparison cannot be shown, with why. The window restoring a remembered choice
  /// then goes back to the whole review (issue #56).
  @ObservationIgnored var firstLoadProblem: ((String) -> Void)?
  /// The comparisons running now, one after another, and which run that is, so a run given up on never
  /// clears a newer one's state.
  @ObservationIgnored private var loadTask: Task<Void, Never>?
  @ObservationIgnored private var loadGeneration = 0
  /// The scratch folder the diff on screen reads the code now from, and the one before it, kept one
  /// comparison longer for loads still reading it. Replacing them deletes the older folder.
  @ObservationIgnored private var scratch: ScratchObjects?
  @ObservationIgnored private var previousScratch: ScratchObjects?

  init(round: Round, repositoryName: String) {
    point = .round(round)
    sidebar.repositoryName = repositoryName
  }

  /// Compares again, against the review's point, unless a comparison is running, in which case one more follows it.
  /// After a comparison was given up on, only ``tryAgain(review:)`` compares again. With `timeLimited` false,
  /// as after Try Again, the comparison runs for as long as it takes.
  func reload(review: WindowReviewModel, timeLimited: Bool = true) {
    // Another point, such as a new round, starts over, even if the last one ran out of time.
    if let current = review.changesSincePoint, current.id != point.id {
      stop()
      follow(current)
    }
    guard !timedOut else { return }
    guard loadTask == nil else {
      needsAnotherLoad = true
      return
    }
    // The clock of the caller's dependencies, as the comparison's diff takes its client from them.
    @Dependency(\.continuousClock) var clock
    isLoading = true
    loadGeneration += 1
    let generation = loadGeneration
    loadTask = Task {
      let activity = ActivityLog.shared.begin("comparing changes since \(point.name) in \(sidebar.repositoryName)")
      defer { ActivityLog.shared.end(activity) }
      repeat {
        needsAnotherLoad = false
        await loadWithinTimeLimit(review: review, generation: generation, clock: timeLimited ? clock : nil)
        // A run given up on can finish late, after another has started.
      } while needsAnotherLoad && generation == loadGeneration && !timedOut && !Task.isCancelled
      guard generation == loadGeneration else { return }
      isLoading = false
      loadTask = nil
    }
  }

  /// Shows or leaves out the upstream changes since the round, and compares again.
  func upstreamToggled(review: WindowReviewModel) {
    showsUpstream.toggle()
    reload(review: review)
  }

  /// Moves to the review's point. Another point's diff and files go at once, so they never show under its name.
  private func follow(_ current: ChangesSincePoint) {
    defer { point = current }
    guard current.id != point.id else { return }
    // A failure now is the new point's, not the restored round's.
    firstLoadProblem = nil
    pointReplaced?()
    timedOut = false
    showsUpstream = false
    diff = nil
    sidebar.files = []
    problem = nil
    upstream = nil
    notCompared = []
    standing = nil
  }

  /// Lists the branch's recent commits again, off the main actor, since the agent may have committed.
  func listCommits(_ git: GitClient, in repository: Repository, comparison: ResolvedComparison) {
    commitListing?.cancel()
    commitListing = Task { [weak self] in
      do {
        let commits = try await Self.recentCommits(git, repository, comparison)
        guard !Task.isCancelled, let self, self.commits != commits else { return }
        self.commits = commits
      } catch {
        guard !Task.isCancelled else { return }
        logger.error("Could not list recent commits: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  @concurrent
  nonisolated private static func recentCommits(
    _ git: GitClient, _ repository: Repository, _ comparison: ResolvedComparison
  ) async throws -> [CommitSummary] {
    try await git.recentCommits(repository, comparison)
  }

  /// Compares again after a comparison was given up on, this time with no time limit, since the reader asked
  /// for it. A comparison that always takes longer than the limit could otherwise never be seen. Comparisons
  /// that follow it, after a refresh during it, have no limit either, until it finishes.
  func tryAgain(review: WindowReviewModel) {
    stop()
    timedOut = false
    reload(review: review, timeLimited: false)
  }

  /// Cancels the comparison running now, such as when the window goes back to the whole review.
  func stop() {
    loadTask?.cancel()
    loadTask = nil
    loadGeneration += 1
    needsAnotherLoad = false
    isLoading = false
  }

  /// One comparison, cancelled if it runs past ``timeLimit`` on `clock`. The banner says so at once, even if
  /// the comparison takes a while to notice. Without a clock, it has no limit.
  private func loadWithinTimeLimit(review: WindowReviewModel, generation: Int, clock: (any Clock<Duration>)?) async {
    let attempt = Task { await load(review: review) }
    let timer = Task {
      guard let clock, (try? await clock.sleep(for: Self.timeLimit)) != nil else { return }
      attempt.cancel()
      guard generation == loadGeneration else { return }
      logger.error("Comparing with \(self.point.name, privacy: .public) took longer than \(Self.timeLimit), so it stopped")
      timedOut = true
      isLoading = false
      loadTask?.cancel()
      loadTask = nil
    }
    await withTaskCancellationHandler {
      await attempt.value
    } onCancel: {
      attempt.cancel()
    }
    timer.cancel()
  }

  private func load(review: WindowReviewModel) async {
    guard !Task.isCancelled else { return }
    guard let current = review.changesSincePoint else {
      problem = "No round has been sent yet."
      return
    }
    follow(current)
    do {
      let since = try await review.changesSince(current, previous: diff?.document, showsUpstream: showsUpstream)
      // A comparison given up on shows nothing it found.
      guard !Task.isCancelled else { return }
      notCompared = since.notCompared
      upstream = since.upstream
      standing = since.standing
      problem = nil
      if let diff, diff.repository.topLevel == since.repository.topLevel {
        diff.commentPolicy = Self.commentPolicy(point: point, document: since.document, reviewedPaths: review.reviewedPaths)
        diff.replaceDocument(since.document, repository: since.repository)
      } else {
        let model = DiffViewModel(document: since.document.laidOut(layout).document, repository: since.repository)
        model.commentPolicy = Self.commentPolicy(
          point: point, document: since.document, reviewedPaths: review.reviewedPaths)
        // The new side is the review's, so its threads show here and comments started here join it.
        review.attachChangesSince(model)
        model.search(searchText)
        model.searchRequested = { [weak self] in self?.searchRequested?() }
        model.generatedFileShowRequested = { [weak self] path in self?.generatedFileShowRequested?(path) }
        model.imageShowRequested = { [weak self] path in self?.imageShowRequested?(path) }
        diff = model
      }
      sidebar.update(from: since.document)
      firstLoadProblem = nil
      documentReplaced?()
      // The comparison before the previous one is no longer shown or read, so its scratch folder goes.
      previousScratch = scratch
      scratch = since.scratch
    } catch {
      guard !Task.isCancelled, !(error is CancellationError) else { return }
      logger.error("Could not compare with \(current.name, privacy: .public): \(WindowReviewModel.message(error), privacy: .public)")
      problem = WindowReviewModel.message(error)
      if let failed = firstLoadProblem {
        firstLoadProblem = nil
        failed(Self.shortReason(error))
      }
    }
  }

  /// Why a comparison failed, in a sentence for the window's note: git's own complaint rather than the command
  /// it ran, which the log keeps.
  static func shortReason(_ error: any Error) -> String {
    if case let GitError.commandFailed(_, _, message) = error {
      let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
      return line.isEmpty ? "git could not compare them." : "git said: \(line)"
    }
    return WindowReviewModel.message(error)
  }

  /// Comments here go on the new side, the code now, which the review's diff shows too (issue #38). A line
  /// removed since the round is only in the round's snapshot, so it cannot take one. A file the review's diff
  /// no longer shows, such as one the agent reverted to the base, has nowhere in the review for a comment.
  static func commentPolicy(point: ChangesSincePoint, document: DiffDocument, reviewedPaths: Set<String>) -> CommentPolicy {
    var unavailable: [String: String] = [:]
    for file in document.files where !reviewedPaths.contains(file.path) {
      unavailable[file.path] =
        "\(file.path) now matches the review's base, so it is not in the review and cannot be commented on. Comment on the review instead."
    }
    return .newSide(
      removedLineReason:
        "Removed since \(point.name), so it cannot be commented on. Comment on the lines that replaced it.",
      unavailableFiles: unavailable)
  }

  /// What the banner says to keep in mind when reading the changes.
  var notes: [String] {
    var notes = point.round.map(Self.notes(for:)) ?? []
    if case let .commit(commit) = point {
      switch standing {
      case let .rewritten(new)?: notes.append("\(commit.id.short) was rewritten as \(new.id.short).")
      case .notOnBranch?: notes.append("\(commit.id.short) is not on the branch now.")
      case .onBranch?, nil: break
      }
    }
    if !notCompared.isEmpty {
      notes.append("Not compared, because their content was not kept: \(notCompared.joined(separator: ", ")).")
    }
    if let upstream {
      let files = upstream.paths.count == 1 ? "1 file" : "\(upstream.paths.count) files"
      let moved = movedNote(upstream)
      if let problem = upstream.problem {
        notes.append("\(moved) The upstream's changes are shown, because they could not be left out: \(problem)")
      } else if upstream.leftOut {
        notes.append("\(moved) The upstream's changes to \(files) are left out.")
        // Only a file on screen can show anything; one with no changes since the round is not.
        let shown = Set(diff?.document.files.map(\.path) ?? [])
        let conflicts = upstream.conflicts.filter(shown.contains)
        if !conflicts.isEmpty {
          let list = ListFormatter.localizedString(byJoining: conflicts)
          notes.append("\(list) changed both upstream and here, so \(conflicts.count == 1 ? "it may show" : "they may show") the upstream's changes too.")
        }
      } else {
        notes.append("\(moved) The upstream's changes to \(files) are shown.")
      }
    }
    if timedOut {
      notes.append(
        "Comparing took longer than \(Self.timeLimitText) seconds, so it stopped. Try again, or show the whole review.")
    }
    return notes
  }

  /// Why there are upstream changes to leave out.
  private func movedNote(_ upstream: UpstreamChanges) -> String {
    switch point {
    case let .round(round):
      "The branch moved onto newer upstream commits since round \(round.number), and the review's base moved from \(upstream.from.short) to \(upstream.to.short)."
    case let .commit(commit):
      "The branch has newer upstream commits than \(commit.id.short), from \(upstream.from.short) to \(upstream.to.short)."
    }
  }

  /// What to keep in mind about a round: whether the agent was working, and what changed unseen.
  private static func notes(for round: Round) -> [String] {
    var notes: [String] = []
    if round.agentBusy == true {
      notes.append("The agent was still working when you sent this, so some of these edits were under way.")
    }
    let unseen = round.changedAfterViewing.count
    if round.changedAfterViewingUnknown {
      notes.append(
        unseen > 0
          ? "\(unseen) or more files changed after you last looked, before you sent. Their edits appear here."
          : "Files may have changed after you last looked, before you sent. Their edits appear here.")
    } else if unseen > 0 {
      notes.append(
        "\(unseen == 1 ? "1 file" : "\(unseen) files") changed after you last looked, before you sent. Their edits appear here.")
    }
    return notes
  }
}

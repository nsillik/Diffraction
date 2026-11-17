import DiffViewer
import Foundation
import Git
import Observation
import OSLog
import ReviewStore

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "changes-since")

/// "Changes since my review": the diff from the latest round's snapshot to the code now, shown in place of the
/// review's diff (see docs/agentic-features.md, "Changes since my review").
///
/// It follows the window's diff: each time the review's diff refreshes, or a round is sent, it compares again.
/// One comparison runs at a time, and changes that arrive meanwhile run one more when it finishes.
@MainActor
@Observable
final class ChangesSinceModel {
  /// The round compared from: the latest one sent.
  private(set) var round: Round
  /// The diff since the round, once it has loaded.
  private(set) var diff: DiffViewModel?
  /// The window's layout, for the first diff. Later documents follow the one on screen.
  @ObservationIgnored var layout = DiffDocument.Layout.sideBySide
  /// The window's search, for the first diff.
  @ObservationIgnored var searchText = ""
  @ObservationIgnored var searchRequested: (() -> Void)?
  @ObservationIgnored var generatedFileShowRequested: ((String) -> Void)?
  /// The changed files, for the sidebar.
  let sidebar = SidebarModel()
  /// Paths that could not be compared, because one side's content was not kept.
  private(set) var notCompared: [String] = []
  /// Why the comparison could not be shown, if it could not.
  private(set) var problem: String?
  private(set) var isLoading = false

  @ObservationIgnored private var needsAnotherLoad = false
  /// The scratch folder the diff on screen reads the code now from, and the one before it, kept one
  /// comparison longer for loads still reading it. Replacing them deletes the older folder.
  @ObservationIgnored private var scratch: ScratchObjects?
  @ObservationIgnored private var previousScratch: ScratchObjects?

  init(round: Round, repositoryName: String) {
    self.round = round
    sidebar.repositoryName = repositoryName
  }

  /// Compares again, against the latest round, unless a comparison is running, in which case one more follows it.
  func reload(review: WindowReviewModel) {
    guard !isLoading else {
      needsAnotherLoad = true
      return
    }
    isLoading = true
    Task {
      repeat {
        needsAnotherLoad = false
        await load(review: review)
      } while needsAnotherLoad
      isLoading = false
    }
  }

  private func load(review: WindowReviewModel) async {
    guard let latest = review.rounds.last else {
      problem = "No round has been sent yet."
      return
    }
    round = latest
    do {
      let since = try await review.changesSince(round: latest, previous: diff?.document)
      notCompared = since.notCompared
      problem = nil
      if let diff, diff.repository.topLevel == since.repository.topLevel {
        diff.commentPolicy = Self.commentPolicy(round: latest, document: since.document, reviewedPaths: review.reviewedPaths)
        diff.replaceDocument(since.document, repository: since.repository)
      } else {
        let model = DiffViewModel(document: since.document.laidOut(layout).document, repository: since.repository)
        model.commentPolicy = Self.commentPolicy(
          round: latest, document: since.document, reviewedPaths: review.reviewedPaths)
        // The new side is the review's, so its threads show here and comments started here join it.
        review.attachChangesSince(model)
        model.search(searchText)
        model.searchRequested = { [weak self] in self?.searchRequested?() }
        model.generatedFileShowRequested = { [weak self] path in self?.generatedFileShowRequested?(path) }
        diff = model
      }
      sidebar.update(from: since.document)
      // The comparison before the previous one is no longer shown or read, so its scratch folder goes.
      previousScratch = scratch
      scratch = since.scratch
    } catch {
      logger.error("Could not compare with round \(latest.number): \(WindowReviewModel.message(error), privacy: .public)")
      problem = WindowReviewModel.message(error)
    }
  }

  /// Comments here go on the new side, the code now, which the review's diff shows too (issue #38). A line
  /// removed since the round is only in the round's snapshot, so it cannot take one. A file the review's diff
  /// no longer shows, such as one the agent reverted to the base, has nowhere in the review for a comment.
  static func commentPolicy(round: Round, document: DiffDocument, reviewedPaths: Set<String>) -> CommentPolicy {
    var unavailable: [String: String] = [:]
    for file in document.files where !reviewedPaths.contains(file.path) {
      unavailable[file.path] =
        "\(file.path) now matches the review's base, so it is not in the review and cannot be commented on. Comment on the review instead."
    }
    return .newSide(
      removedLineReason:
        "Removed since round \(round.number), so it cannot be commented on. Comment on the lines that replaced it.",
      unavailableFiles: unavailable)
  }

  /// What the banner says about the round: when it was sent, and what to keep in mind when reading the changes.
  var notes: [String] {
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
    if !notCompared.isEmpty {
      notes.append("Not compared, because their content was not kept: \(notCompared.joined(separator: ", ")).")
    }
    return notes
  }
}

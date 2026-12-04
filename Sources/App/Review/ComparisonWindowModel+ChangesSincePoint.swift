import Foundation
import Git
import ReviewStore

/// Choosing what the changes since are counted from (see docs/agentic-features.md, "Changes since my review",
/// issue #74).
extension ComparisonWindowModel {
  /// What Show Changes Since would count from: "Last Round", or the point chosen in this window.
  var changesSinceName: String {
    guard let review, review.hasChosenPoint, let point = review.changesSincePoint else { return "Last Round" }
    return point.titleName
  }

  /// What the toolbar's toggle does.
  var changesSinceHelp: String {
    guard changesSince == nil else { return "Show the whole review again" }
    guard let review, review.hasChosenPoint, let point = review.changesSincePoint else {
      return "Show only what changed since you last sent the review"
    }
    return "Show only what changed since \(point.name)"
  }

  /// Counts the changes since from a round or a commit, in this window, until a new round is recorded.
  func changesSincePointChosen(_ point: ChangesSincePoint) {
    guard let changesSince, let review else { return }
    review.countChangesSince(point)
    changesSince.reload(review: review)
  }

  /// Counts the changes since from the commit a typed revision names. Returns why it cannot, if it cannot. A
  /// cancelled call changes nothing.
  func changesSinceRevisionEntered(_ revision: String) async -> String? {
    guard let repository else { return "The repository has not loaded." }
    do {
      let commit = try await Self.commit(git, repository, revision.trimmingCharacters(in: .whitespacesAndNewlines))
      guard !Task.isCancelled else { return nil }
      changesSincePointChosen(.commit(commit))
      return nil
    } catch {
      return WindowReviewModel.message(error)
    }
  }

  @concurrent
  nonisolated private static func commit(_ git: GitClient, _ repository: Repository, _ revision: String) async throws
    -> CommitSummary
  {
    try await git.commit(repository, revision)
  }

  /// Lists the commits the banner's menu offers.
  func listChangesSinceCommits() {
    guard let changesSince, let diff else { return }
    changesSince.listCommits(git, in: diff.repository, comparison: diff.document.comparison)
  }

  /// A round recorded or undone in another window on the same review changes what this one compares with.
  func changesSinceRoundsMayHaveChanged() {
    guard let changesSince, let review, let point = review.changesSincePoint, point.id != changesSince.point.id else {
      return
    }
    changesSince.reload(review: review)
  }
}

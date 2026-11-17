import Dependencies
import DiffViewer
import Foundation
import Git
import Observation
import OSLog

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "commits")

/// One commit of a range, shown in place of the range's whole diff (see docs/ux.md, "Sidebar").
///
/// A commit never changes, so its diff loads once and has no live refresh. Comments belong to the range's
/// review, so its diff offers none.
@MainActor
@Observable
final class CommitDiffModel {
  let commit: CommitSummary
  let sidebar = SidebarModel()
  private(set) var diff: DiffViewModel?
  private(set) var problem: String?

  @ObservationIgnored @Dependency(\.diff) var diffClient

  init(commit: CommitSummary, repositoryName: String) {
    self.commit = commit
    sidebar.repositoryName = repositoryName
  }

  /// A commit's lines are its own version of each file, usually not the code now, so its diff takes no comments
  /// (issue #38). Comments belong to the range's review.
  static let commentPolicy = CommentPolicy.nothing(
    reason: "Comments belong to the whole range, not one commit. Choose All Changes (\u{2303}\u{2318}0) to comment.")

  /// Loads the commit against its first parent, with the window's layout and search.
  func load(
    repository: Repository, layout: DiffDocument.Layout, searchText: String,
    configure: (DiffViewModel) -> Void
  ) async {
    do {
      let document = try await Self.loadDocument(diffClient, repository, commit.id)
      let model = DiffViewModel(document: document.laidOut(layout).document, repository: repository)
      model.commentPolicy = Self.commentPolicy
      configure(model)
      model.search(searchText)
      sidebar.update(from: document)
      diff = model
    } catch {
      logger.error("Could not load commit \(self.commit.id.short, privacy: .public): \(error.localizedDescription, privacy: .public)")
      problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  /// Loads the commit again with another repository value, such as after Show Diff on a generated file,
  /// keeping the reader's place.
  func reload(repository: Repository) async {
    guard let diff else { return }
    do {
      let document = try await Self.loadDocument(diffClient, repository, commit.id)
      diff.replaceDocument(document, repository: repository)
      sidebar.update(from: document)
    } catch {
      logger.error("Could not reload commit \(self.commit.id.short, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }
  }

  @concurrent
  nonisolated private static func loadDocument(_ client: DiffClient, _ repository: Repository, _ commit: ObjectID)
    async throws -> DiffDocument
  {
    try await client.document(repository, .revision(commit.rawValue), nil)
  }
}

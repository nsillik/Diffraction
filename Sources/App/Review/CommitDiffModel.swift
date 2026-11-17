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

  /// Loads the commit against its first parent, with the window's layout and search.
  func load(
    repository: Repository, layout: DiffDocument.Layout, searchText: String,
    configure: (DiffViewModel) -> Void
  ) async {
    do {
      let document = try await Self.loadDocument(diffClient, repository, commit.id)
      let model = DiffViewModel(document: document.laidOut(layout).document, repository: repository)
      model.allowsComments = false
      configure(model)
      model.search(searchText)
      sidebar.update(from: document)
      diff = model
    } catch {
      logger.error("Could not load commit \(self.commit.id.short, privacy: .public): \(error.localizedDescription, privacy: .public)")
      problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
  }

  @concurrent
  nonisolated private static func loadDocument(_ client: DiffClient, _ repository: Repository, _ commit: ObjectID)
    async throws -> DiffDocument
  {
    try await client.document(repository, .revision(commit.rawValue), nil)
  }
}

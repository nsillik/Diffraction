import Dependencies
import Foundation
import Git
import Observation
import ReviewStore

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
  private(set) var content = Content.loading
  let sidebar = SidebarModel()
  var isInspectorPresented = false

  @ObservationIgnored @Dependency(\.git) var git

  init(repositoryPath: String, comparison: Comparison) {
    self.repositoryPath = repositoryPath
    self.comparison = comparison
  }

  var title: String {
    repository?.name ?? (repositoryPath as NSString).lastPathComponent
  }

  var subtitle: String {
    switch comparison {
    case .workingTree:
      guard let repository else { return "Working Tree" }
      return "Working Tree against HEAD (\(repository.head.displayName))"
    default:
      return comparison.title
    }
  }

  func matches(path: String, comparison: Comparison) -> Bool {
    guard comparison == self.comparison else { return false }
    return path == repositoryPath || path == repository?.topLevel
  }

  func task() async {
    await load()
  }

  func reloadButtonTapped() async {
    await load()
  }

  func inspectorButtonTapped() {
    isInspectorPresented.toggle()
  }

  private func load() async {
    if repository == nil { content = .loading }
    do {
      let repository = try await git.locateRepository(repositoryPath)
      self.repository = repository
      guard comparison == .workingTree else {
        content = .unsupported(comparison)
        return
      }
      sidebar.files = try await git.changedFiles(repository, comparison)
      sidebar.repositoryName = repository.name
      content = .loaded
    } catch {
      content = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }
  }
}

@MainActor
@Observable
final class SidebarModel {
  struct Group: Identifiable, Equatable {
    var directory: String
    var files: [ChangedFile]
    var id: String { directory }
  }

  var files: [ChangedFile] = []
  var repositoryName = ""
  var selection: ChangedFile.ID?

  var groups: [Group] {
    Dictionary(grouping: files) { ($0.path as NSString).deletingLastPathComponent }
      .map { Group(directory: $0.key, files: $0.value.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) }
      .sorted { lhs, rhs in
        if lhs.directory.isEmpty != rhs.directory.isEmpty { return lhs.directory.isEmpty }
        return lhs.directory.localizedStandardCompare(rhs.directory) == .orderedAscending
      }
  }

  func title(for group: Group) -> String {
    group.directory.isEmpty ? repositoryName : group.directory
  }

  var summary: String {
    let untracked = files.filter { $0.status == .untracked }.count
    let count = files.count == 1 ? "1 changed file" : "\(files.count) changed files"
    return untracked == 0 ? count : "\(count), \(untracked) untracked"
  }
}

import Dependencies
import DiffViewer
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
  /// The diff on screen, once a document has loaded. A reload keeps it and gives it the new document.
  private(set) var diff: DiffViewModel?
  let sidebar = SidebarModel()
  var isInspectorPresented = false

  @ObservationIgnored @Dependency(\.git) var git
  @ObservationIgnored @Dependency(\.diff) var diffClient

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

  /// The sidebar's selection: the file the reader is in.
  var selectedFilePath: String? {
    guard let diff, let index = diff.currentFileIndex, diff.document.files.indices.contains(index) else { return nil }
    return diff.document.files[index].path
  }

  /// Choosing a file in the sidebar scrolls the diff to it.
  func sidebarFileSelected(_ path: String?) {
    guard let path, let diff, let index = diff.document.files.firstIndex(where: { $0.path == path }) else { return }
    diff.fileSelected(index)
  }

  private func load() async {
    if repository == nil { content = .loading }
    do {
      let repository = try await git.locateRepository(repositoryPath)
      self.repository = repository
      // A later document follows the one on screen, so generations and row ids never repeat in a window.
      let document = try await diffClient.document(repository, comparison, diff?.document)
      if let diff, diff.repository == repository, diff.document.comparison.comparison == document.comparison.comparison {
        diff.replaceDocument(document)
      } else {
        diff = DiffViewModel(document: document, repository: repository)
      }
      sidebar.repositoryName = repository.name
      sidebar.files = document.files.map { ChangedFile(path: $0.path, status: $0.status) }
      content = .loaded
    } catch let GitError.unsupportedComparison(comparison) {
      content = .unsupported(comparison)
    } catch {
      content = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }
  }
}

/// The sidebar's files, grouped by directory.
///
/// Files keep the document's order, which is also the diff's order, so the sidebar and the diff list
/// files the same way. Groups appear in the order of their first file.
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

  var groups: [Group] {
    var groups: [Group] = []
    var indexOfDirectory: [String: Int] = [:]
    for file in files {
      let directory = (file.path as NSString).deletingLastPathComponent
      if let index = indexOfDirectory[directory] {
        groups[index].files.append(file)
      } else {
        indexOfDirectory[directory] = groups.count
        groups.append(Group(directory: directory, files: [file]))
      }
    }
    return groups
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

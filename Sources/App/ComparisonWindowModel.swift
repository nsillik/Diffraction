import Dependencies
import DiffViewer
import Foundation
import Git
import Observation
import OSLog
import ReviewStore

private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "refresh")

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
  /// Why live updates stopped, when they cannot continue, such as after the repository moved.
  private(set) var liveUpdatesProblem: String?

  @ObservationIgnored @Dependency(\.git) var git
  @ObservationIgnored @Dependency(\.diff) var diffClient
  @ObservationIgnored @Dependency(\.refresh) var refreshClient
  @ObservationIgnored @Dependency(\.continuousClock) var clock
  /// Created before the first document loads, so changes made during that load are not lost.
  @ObservationIgnored private var refresher: (any DocumentRefresher)?
  @ObservationIgnored private let documentLoaded: AsyncStream<Void>
  @ObservationIgnored private let documentLoadedContinuation: AsyncStream<Void>.Continuation

  /// How long the sidebar marks a file that just updated.
  static let updateMarkDuration: Duration = .seconds(8)

  init(repositoryPath: String, comparison: Comparison) {
    self.repositoryPath = repositoryPath
    self.comparison = comparison
    (documentLoaded, documentLoadedContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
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

  /// What an empty diff means for this comparison.
  var noChangesDescription: String {
    switch comparison {
    case .workingTree: "The working tree matches HEAD."
    case .staged: "Nothing is staged."
    case .revision, .pullRequest: "Both sides of this comparison match."
    }
  }

  func matches(path: String, comparison: Comparison) -> Bool {
    guard comparison == self.comparison else { return false }
    return path == repositoryPath || path == repository?.topLevel
  }

  /// Loads the document, then keeps it current until the window's task is cancelled.
  func task() async {
    await load()
    await refreshLoop()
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

  /// Loads the document once. ``task()`` also keeps it current.
  func load() async {
    if repository == nil { content = .loading }
    do {
      let repository = try await Self.locateRepository(git, repositoryPath)
      self.repository = repository
      if refresher == nil { refresher = refreshClient.refresher(repository, comparison) }
      // A later document follows the one on screen, so generations and row ids never repeat in a window.
      let document = try await Self.loadDocument(diffClient, repository, comparison, following: diff?.document)
      if let diff, diff.repository == repository, diff.document.comparison.comparison == document.comparison.comparison {
        diff.replaceDocument(document)
      } else {
        diff = DiffViewModel(document: document, repository: repository)
      }
      sidebar.repositoryName = repository.name
      sidebar.files = document.files.map { ChangedFile(path: $0.path, status: $0.status) }
      content = .loaded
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
  /// next change, as the refresh contract says. The loop ends when its task is cancelled, or when the
  /// refresher stops for good, such as after the repository moved.
  private func refreshLoop() async {
    while !Task.isCancelled {
      guard let refresher, let diff else {
        for await _ in documentLoaded { break }
        continue
      }
      let previous = diff.document
      do {
        let update = try await Self.next(refresher, after: previous)
        let received = ContinuousClock.now
        await diff.prefetch(for: update)
        let prefetched = ContinuousClock.now
        if diff.apply(update) {
          documentDidRefresh(from: previous, to: update.document)
          logger.info(
            "Applied generation \(update.document.generation): prefetch \((prefetched - received).milliseconds) ms, apply \((ContinuousClock.now - prefetched).milliseconds) ms, \(update.document.rows.count) rows")
        } else {
          logger.info("Refused a refresh from generation \(update.mapping.fromGeneration); showing \(diff.document.generation)")
        }
      } catch is CancellationError {
        return
      } catch let error as RefreshError {
        logger.error("Live updates stopped: \(String(describing: error), privacy: .public)")
        liveUpdatesProblem = error.localizedDescription
        return
      } catch {
        logger.error("A refresh failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Updates the sidebar after a refresh: its files, and a mark on each file that changed.
  private func documentDidRefresh(from previous: DiffDocument, to document: DiffDocument) {
    sidebar.files = document.files.map { ChangedFile(path: $0.path, status: $0.status) }
    // Rows keep their ids unless they changed, so a file with a new id changed or is new.
    var updated: [String] = []
    for file in document.files where file.rows.contains(where: { document.rows[$0].id >= previous.nextRowID }) {
      updated.append(file.path)
    }
    guard !updated.isEmpty else { return }
    let marks = sidebar.markUpdated(updated)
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
  /// Files that just updated, each with the mark that set it, so an older mark's expiry leaves a newer one.
  private(set) var updatedFiles: [String: Int] = [:]
  @ObservationIgnored private var nextMark = 0

  /// Marks files as just updated, and returns the marks so they can be cleared later.
  func markUpdated(_ paths: [String]) -> [String: Int] {
    var marks: [String: Int] = [:]
    for path in paths {
      nextMark += 1
      updatedFiles[path] = nextMark
      marks[path] = nextMark
    }
    return marks
  }

  /// Clears marks, unless a later update set them again.
  func clearUpdateMarks(_ marks: [String: Int]) {
    for (path, mark) in marks where updatedFiles[path] == mark { updatedFiles[path] = nil }
  }

  func isUpdated(_ path: String) -> Bool { updatedFiles[path] != nil }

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

extension Duration {
  /// Whole milliseconds, for logs.
  fileprivate var milliseconds: Int64 { components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000 }
}

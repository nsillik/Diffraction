import CoreServices
import Dependencies
import Foundation
import Synchronization

/// A batch of file changes that can affect a comparison.
public struct RepositoryChange: Sendable {
  /// When the first event of the batch arrived. The refresh delay is timed from the first event of a burst.
  public var time: ContinuousClock.Instant
  /// Changed paths: relative to the top level for working-tree files, or under `.git/` for git state.
  /// Empty for a rescan or a moved root.
  public var paths: [String]
  public var kind: Kind

  public enum Kind: Sendable, Equatable {
    /// The paths changed.
    case files
    /// Events were dropped, or too many arrived to filter, so anything may have changed.
    case rescan
    /// The repository's folder was moved or deleted. Nothing more will be reported from it.
    case rootChanged
  }

  public init(time: ContinuousClock.Instant, paths: [String], kind: Kind = .files) {
    self.time = time
    self.paths = paths
    self.kind = kind
  }
}

/// Watches a repository with FSEvents (see docs/tech-stack.md, "Running git").
///
/// In the repository's own git directory, only `HEAD`, `index`, `refs/`, and `packed-refs` count. In a
/// linked worktree's common directory, only `refs/` and `packed-refs` count. Working-tree paths that git
/// ignores do not count. The stream stops watching when its consumer stops iterating.
public struct RepositoryWatcherClient: Sendable {
  public var changes: @Sendable (_ repository: Repository) -> AsyncStream<RepositoryChange>

  public init(changes: @escaping @Sendable (_ repository: Repository) -> AsyncStream<RepositoryChange>) {
    self.changes = changes
  }
}

extension RepositoryWatcherClient: DependencyKey {
  public static var liveValue: RepositoryWatcherClient {
    RepositoryWatcherClient { repository in
      @Dependency(\.tools) var tools
      return RepositoryWatcher.changes(
        in: repository,
        ignoring: { paths in
          guard let git = try? await Git(tools: tools.environment()) else { return nil }
          return await git.ignored(paths, in: repository)
        },
        tracksFilesUnder: { directory in
          guard let git = try? await Git(tools: tools.environment()) else { return true }
          return await git.tracksFiles(under: directory, in: repository)
        })
    }
  }

  /// Never reports a change.
  public static var previewValue: RepositoryWatcherClient {
    RepositoryWatcherClient { _ in AsyncStream { _ in } }
  }

  public static var testValue: RepositoryWatcherClient {
    RepositoryWatcherClient { _ in
      reportIssue("RepositoryWatcherClient.changes is not implemented")
      return AsyncStream { $0.finish() }
    }
  }
}

extension DependencyValues {
  public var repositoryWatcher: RepositoryWatcherClient {
    get { self[RepositoryWatcherClient.self] }
    set { self[RepositoryWatcherClient.self] = newValue }
  }
}

enum RepositoryWatcher {
  /// More pending paths than this are not filtered: the batch becomes a rescan.
  static let backlogLimit = 5_000

  /// Watchers whose FSEvents stream is running. For tests of shutdown.
  static let activeStreams = Atomic<Int>(0)
  /// Filter workers that are running, each of which may be waiting on git. For tests of shutdown.
  static let activeWorkers = Atomic<Int>(0)

  /// Sorts raw event paths into working-tree paths and relevant git paths, dropping the rest.
  ///
  /// The most specific root wins: a linked worktree's git directory lies inside the common directory,
  /// and the main checkout's `.git` lies inside its top level.
  static func classify(_ paths: [String], repository: Repository) -> (workingTree: [String], git: [String]) {
    let shared = repository.commonDirectory != repository.gitDirectory
    var workingTree: [String] = []
    var git: [String] = []
    for path in paths {
      if let relative = relativePath(path, under: repository.gitDirectory) {
        if isRelevantGitPath(relative, shared: false) { git.append(".git/" + relative) }
      } else if shared, let relative = relativePath(path, under: repository.commonDirectory) {
        if isRelevantGitPath(relative, shared: true) { git.append(".git/" + relative) }
      } else if let relative = relativePath(path, under: repository.topLevel), !relative.isEmpty {
        // A nested repository's own git directory, or this one's under another name.
        if relative == ".git" || relative.hasPrefix(".git/") || relative.contains("/.git/") { continue }
        workingTree.append(relative)
      }
    }
    return (workingTree, git)
  }

  static func relativePath(_ path: String, under root: String) -> String? {
    if path == root { return "" }
    return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
  }

  /// Paths in a git directory that change what a comparison shows. Lock files are left out: git renames each
  /// into place, which reports the final path. A worktree's `HEAD` and `index` are its own, while `refs/` and
  /// `packed-refs` in the common directory are shared by every worktree.
  static func isRelevantGitPath(_ relative: String, shared: Bool) -> Bool {
    guard !relative.hasSuffix(".lock") else { return false }
    if relative.hasPrefix("refs/") || relative == "packed-refs" { return true }
    return !shared && (relative == "HEAD" || relative == "index")
  }

  /// Whether a change makes cached "ignored" answers stale.
  static func changesIgnoreRules(_ paths: [String], repository: Repository) -> Bool {
    paths.contains { path in
      (path as NSString).lastPathComponent == ".gitignore"
        || relativePath(path, under: repository.gitDirectory) == "info/exclude"
        || relativePath(path, under: repository.commonDirectory) == "info/exclude"
    }
  }

  /// - Parameters:
  ///   - ignoring: Which of the given paths git ignores, or nil if it could not tell. Directories end in `/`.
  ///   - tracksFilesUnder: Whether git tracks any file under a directory, which then is never cached as ignored.
  ///   - cacheChanged: Called with the ignored-directory cache whenever it changes. For tests.
  static func changes(
    in repository: Repository,
    latency: TimeInterval = 0.01,
    ignoring: @escaping @Sendable ([String]) async -> Set<String>?,
    tracksFilesUnder: @escaping @Sendable (String) async -> Bool,
    cacheChanged: (@Sendable (Set<String>) -> Void)? = nil
  ) -> AsyncStream<RepositoryChange> {
    AsyncStream { continuation in
      let queue = DispatchQueue(label: "dev.diffraction.watcher")
      let filter = ChangeFilter(
        repository: repository, continuation: continuation, ignoring: ignoring, tracksFilesUnder: tracksFilesUnder,
        cacheChanged: cacheChanged)
      let handler = EventHandler { paths, flags in filter.receive(paths: paths, flags: flags) }
      let roots = Array(Set([repository.topLevel, repository.gitDirectory, repository.commonDirectory]))
      guard let stream = handler.start(roots: roots, latency: latency, queue: queue) else {
        continuation.finish()
        return
      }
      activeStreams.add(1, ordering: .relaxed)
      let box = StreamBox(stream)
      continuation.onTermination = { _ in
        filter.stop()
        queue.async {
          FSEventStreamStop(box.stream)
          FSEventStreamInvalidate(box.stream)
          FSEventStreamRelease(box.stream)
          activeStreams.subtract(1, ordering: .relaxed)
        }
      }
    }
  }

  /// Merges event batches and filters them one at a time, so a flood of ignored files costs a few git calls
  /// rather than one per batch. Ignored directories are cached, and the backlog is bounded.
  final class ChangeFilter: Sendable {
    private struct State {
      var paths: [String] = []
      var pathSet: Set<String> = []
      var gitPaths: Set<String> = []
      var firstTime: ContinuousClock.Instant?
      var rescan = false
      var ignoredDirectories: Set<String> = []
      /// Bumped whenever the cache is cleared, so an answer computed before then is not cached.
      var cacheGeneration = 0
      var worker: Task<Void, Never>?
      var stopped = false
    }

    private let repository: Repository
    private let continuation: AsyncStream<RepositoryChange>.Continuation
    private let ignoring: @Sendable ([String]) async -> Set<String>?
    private let tracksFilesUnder: @Sendable (String) async -> Bool
    private let cacheChanged: (@Sendable (Set<String>) -> Void)?
    private let state = Mutex(State())

    init(
      repository: Repository,
      continuation: AsyncStream<RepositoryChange>.Continuation,
      ignoring: @escaping @Sendable ([String]) async -> Set<String>?,
      tracksFilesUnder: @escaping @Sendable (String) async -> Bool,
      cacheChanged: (@Sendable (Set<String>) -> Void)? = nil
    ) {
      self.repository = repository
      self.continuation = continuation
      self.ignoring = ignoring
      self.tracksFilesUnder = tracksFilesUnder
      self.cacheChanged = cacheChanged
    }

    func receive(paths: [String], flags: [FSEventStreamEventFlags]) {
      let time = ContinuousClock.now
      if flags.contains(where: { $0 & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 }) {
        continuation.yield(RepositoryChange(time: time, paths: [], kind: .rootChanged))
        return
      }
      let rescanFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
          | kFSEventStreamEventFlagKernelDropped)
      let rescan = flags.contains { $0 & rescanFlags != 0 }
      let (workingTree, git) = RepositoryWatcher.classify(paths, repository: repository)
      let rulesChanged = RepositoryWatcher.changesIgnoreRules(paths, repository: repository)

      state.withLock { state in
        guard !state.stopped else { return }
        // A file under an ignored directory becomes tracked through the index (`git add -f`) or a checkout
        // (HEAD), so either clears the cache, as does a change to the ignore rules.
        // Dropped events may have hidden any of those changes, including during an in-flight lookup.
        if rescan || rulesChanged || git.contains(where: { $0 == ".git/index" || $0 == ".git/HEAD" }) {
          state.ignoredDirectories.removeAll()
          state.cacheGeneration += 1
          cacheChanged?([])
        }
        var added = false
        for path in workingTree where !state.pathSet.contains(path) {
          // Paths under a directory already known to be ignored never reach git.
          if state.ignoredDirectories.contains(where: { path.hasPrefix($0) }) { continue }
          state.paths.append(path)
          state.pathSet.insert(path)
          added = true
        }
        if !git.isEmpty {
          state.gitPaths.formUnion(git)
          added = true
        }
        if rescan || rulesChanged {
          state.rescan = true
          added = true
        }
        if state.paths.count > RepositoryWatcher.backlogLimit {
          state.paths.removeAll()
          state.pathSet.removeAll()
          state.rescan = true
        }
        guard added else { return }
        if state.firstTime == nil { state.firstTime = time }
        if state.worker == nil {
          RepositoryWatcher.activeWorkers.add(1, ordering: .relaxed)
          state.worker = Task { await self.drain() }
        }
      }
    }

    func stop() {
      state.withLock { state in
        state.stopped = true
        state.worker?.cancel()
        state.worker = nil
      }
    }

    private struct Batch {
      var paths: [String]
      var git: [String]
      var time: ContinuousClock.Instant
      var rescan: Bool
    }

    /// Filters and reports pending batches until none are left.
    private func drain() async {
      // Counted from when the worker is created, under the lock, until it returns.
      defer { RepositoryWatcher.activeWorkers.subtract(1, ordering: .relaxed) }
      while !Task.isCancelled {
        let batch = state.withLock { state -> Batch? in
          guard let time = state.firstTime, !state.stopped else {
            state.worker = nil
            return nil
          }
          let batch = Batch(paths: state.paths, git: Array(state.gitPaths), time: time, rescan: state.rescan)
          state.paths = []
          state.pathSet = []
          state.gitPaths = []
          state.firstTime = nil
          state.rescan = false
          return batch
        }
        guard let batch else { return }
        if batch.rescan {
          continuation.yield(RepositoryChange(time: batch.time, paths: [], kind: .rescan))
          continue
        }
        // Git state changed, so a refresh is due anyway: no need to ask about ignored files.
        if !batch.git.isEmpty {
          continuation.yield(RepositoryChange(time: batch.time, paths: batch.git + batch.paths))
          continue
        }
        let kept = await notIgnored(batch.paths)
        if !kept.isEmpty, !Task.isCancelled { continuation.yield(RepositoryChange(time: batch.time, paths: kept)) }
      }
    }

    /// Asks git once about the batch's directories and files. Directories found ignored, with no tracked
    /// files under them, are cached so that later events under them are dropped without asking.
    private func notIgnored(_ paths: [String]) async -> [String] {
      var directories = Set<String>()
      for path in paths {
        var components = Array(path.split(separator: "/", omittingEmptySubsequences: false).dropLast())
        while !components.isEmpty {
          directories.insert(components.joined(separator: "/") + "/")
          components.removeLast()
        }
      }
      let sortedDirectories = directories.sorted()
      let generation = state.withLock { $0.cacheGeneration }
      guard let ignored = await ignoring(sortedDirectories + paths) else { return paths }
      var newlyIgnored: [String] = []
      for directory in sortedDirectories where ignored.contains(directory) {
        // Only the outermost ignored directory, and only when no tracked file lives under it.
        guard !newlyIgnored.contains(where: { directory.hasPrefix($0) }) else { continue }
        if await !tracksFilesUnder(directory) { newlyIgnored.append(directory) }
      }
      if !newlyIgnored.isEmpty {
        let cached = newlyIgnored
        state.withLock { state in
          guard state.cacheGeneration == generation else { return }
          state.ignoredDirectories.formUnion(cached)
          cacheChanged?(state.ignoredDirectories)
        }
      }
      return paths.filter { path in
        !ignored.contains(path) && !newlyIgnored.contains(where: { path.hasPrefix($0) })
      }
    }
  }

  /// An event stream, touched only on its dispatch queue after it starts.
  final class StreamBox: @unchecked Sendable {
    let stream: FSEventStreamRef

    init(_ stream: FSEventStreamRef) {
      self.stream = stream
    }
  }

  /// Receives FSEvents callbacks. The stream keeps it alive through its context.
  final class EventHandler: Sendable {
    let handle: @Sendable ([String], [FSEventStreamEventFlags]) -> Void

    init(handle: @escaping @Sendable ([String], [FSEventStreamEventFlags]) -> Void) {
      self.handle = handle
    }

    func start(roots: [String], latency: TimeInterval, queue: DispatchQueue) -> FSEventStreamRef? {
      var context = FSEventStreamContext(
        version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
        retain: { info in
          guard let info else { return nil }
          _ = Unmanaged<EventHandler>.fromOpaque(info).retain()
          return UnsafeRawPointer(info)
        },
        release: { info in
          guard let info else { return }
          Unmanaged<EventHandler>.fromOpaque(info).release()
        },
        copyDescription: nil)
      let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let handler = Unmanaged<EventHandler>.fromOpaque(info).takeUnretainedValue()
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        handler.handle((0..<count).map { String(cString: names[$0]) }, (0..<count).map { flags[$0] })
      }
      let flags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
      guard
        let stream = FSEventStreamCreate(
          nil, callback, &context, roots.map { realPath($0) } as CFArray,
          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
      else { return nil }
      FSEventStreamSetDispatchQueue(stream, queue)
      guard FSEventStreamStart(stream) else {
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        return nil
      }
      return stream
    }

    private func realPath(_ path: String) -> String {
      guard let resolved = realpath(path, nil) else { return path }
      defer { free(resolved) }
      return String(cString: resolved)
    }
  }
}

extension Git {
  /// Which of `paths` git ignores. Directories end in `/`. Tracked files are never ignored. Nil when git
  /// could not answer, in which case nothing counts as ignored.
  func ignored(_ paths: [String], in repository: Repository) async -> Set<String>? {
    var ignored = Set<String>()
    for start in stride(from: 0, to: paths.count, by: 500) {
      let chunk = Array(paths[start..<min(start + 500, paths.count)])
      // Exit status 1 means none of them is ignored. `-z` needs `--stdin`, so names come one per line,
      // unquoted. A name with a newline in it then counts as not ignored, which only costs a refresh.
      guard let result = try? await run(["-c", "core.quotePath=false", "check-ignore", "--"] + chunk, in: repository),
        result.status == 0 || result.status == 1
      else { return nil }
      ignored.formUnion(Git.lines(result.standardOutput))
    }
    return ignored
  }

  /// Whether git tracks any file under a directory. It stops reading at the first one.
  func tracksFiles(under directory: String, in repository: Repository) async -> Bool {
    guard
      let result = try? await run(
        ["ls-files", "-z", "--", ":(top,literal)\(directory)"], in: repository, stopWhen: { !$0.isEmpty })
    else { return true }
    return result.status != 0 || !result.standardOutput.isEmpty
  }
}

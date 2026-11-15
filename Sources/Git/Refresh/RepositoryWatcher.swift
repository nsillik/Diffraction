import CoreServices
import Dependencies
import Foundation
import Synchronization

/// A batch of file changes that can affect a comparison.
public struct RepositoryChange: Sendable {
  /// When the first event of the batch arrived. The refresh delay is timed from the first event of a burst.
  public var time: ContinuousClock.Instant
  /// Changed paths: relative to the top level for working-tree files, or under `.git/` for git state.
  public var paths: [String]

  public init(time: ContinuousClock.Instant, paths: [String]) {
    self.time = time
    self.paths = paths
  }
}

/// Watches a repository with FSEvents (see docs/tech-stack.md, "Running git").
///
/// Under `.git`, only `HEAD`, `refs/`, `packed-refs`, and `index` count. Working-tree paths that git ignores
/// do not count. The stream stops watching when its consumer stops iterating.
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
      return RepositoryWatcher.changes(in: repository) { paths in
        guard let git = try? await Git(tools: tools.environment()) else { return paths }
        return await git.notIgnored(paths, in: repository)
      }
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
  /// Paths under a git directory that change what a comparison shows.
  /// Lock files are left out: git renames each one into place, which reports the final path.
  static func isRelevantGitPath(_ relative: String) -> Bool {
    guard !relative.hasSuffix(".lock") else { return false }
    return relative == "HEAD" || relative == "index" || relative == "packed-refs" || relative.hasPrefix("refs/")
  }

  /// Sorts raw event paths into working-tree paths and relevant git paths, dropping the rest.
  static func classify(_ paths: [String], repository: Repository) -> (workingTree: [String], git: [String]) {
    let gitDirectories = Array(Set([repository.gitDirectory, repository.commonDirectory]))
    var workingTree: [String] = []
    var git: [String] = []
    for path in paths {
      if let directory = gitDirectories.first(where: { path == $0 || path.hasPrefix($0 + "/") }) {
        let relative = path == directory ? "" : String(path.dropFirst(directory.count + 1))
        if isRelevantGitPath(relative) { git.append(".git/" + relative) }
      } else if path.hasPrefix(repository.topLevel + "/") {
        let relative = String(path.dropFirst(repository.topLevel.count + 1))
        // A nested repository's own git directory, or this one's under another name.
        if relative == ".git" || relative.hasPrefix(".git/") || relative.contains("/.git/") { continue }
        workingTree.append(relative)
      }
    }
    return (workingTree, git)
  }

  static func changes(
    in repository: Repository,
    latency: TimeInterval = 0.01,
    filter: @escaping @Sendable ([String]) async -> [String]
  ) -> AsyncStream<RepositoryChange> {
    AsyncStream { continuation in
      let queue = DispatchQueue(label: "dev.diffraction.watcher")
      // Batches are filtered one at a time, in order.
      let pending = Mutex<Task<Void, Never>?>(nil)
      let handler = EventHandler { paths in
        let time = ContinuousClock.now
        let (workingTree, git) = classify(paths, repository: repository)
        guard !workingTree.isEmpty || !git.isEmpty else { return }
        pending.withLock { previous in
          previous = Task { [previous] in
            await previous?.value
            let kept = workingTree.isEmpty ? [] : await filter(workingTree)
            if !kept.isEmpty || !git.isEmpty { continuation.yield(RepositoryChange(time: time, paths: git + kept)) }
          }
        }
      }
      let roots = Array(Set([repository.topLevel, repository.gitDirectory, repository.commonDirectory]))
      guard let stream = handler.start(roots: roots, latency: latency, queue: queue) else {
        continuation.finish()
        return
      }
      let box = StreamBox(stream)
      continuation.onTermination = { _ in
        queue.async {
          FSEventStreamStop(box.stream)
          FSEventStreamInvalidate(box.stream)
          FSEventStreamRelease(box.stream)
        }
        pending.withLock { $0?.cancel() }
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
    let handle: @Sendable ([String]) -> Void

    init(handle: @escaping @Sendable ([String]) -> Void) {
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
      let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
        guard let info else { return }
        let handler = Unmanaged<EventHandler>.fromOpaque(info).takeUnretainedValue()
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        handler.handle((0..<count).map { String(cString: names[$0]) })
      }
      let flags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
      guard
        let stream = FSEventStreamCreate(
          nil, callback, &context, roots.map { realPath($0) } as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
          latency, flags)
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
  /// The paths that git does not ignore. Tracked files are never ignored.
  func notIgnored(_ paths: [String], in repository: Repository) async -> [String] {
    var ignored = Set<String>()
    for start in stride(from: 0, to: paths.count, by: 200) {
      let chunk = Array(paths[start..<min(start + 200, paths.count)])
      // Exit status 1 means none of them is ignored. `-z` needs `--stdin`, so names come one per line,
      // unquoted. A name with a newline in it then counts as not ignored, which only costs a refresh.
      guard let result = try? await run(["-c", "core.quotePath=false", "check-ignore", "--"] + chunk, in: repository),
        result.status == 0 || result.status == 1
      else { return paths }
      ignored.formUnion(Git.lines(result.standardOutput))
    }
    return paths.filter { !ignored.contains($0) }
  }
}

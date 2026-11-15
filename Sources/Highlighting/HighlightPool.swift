import Darwin
import Foundation
import Synchronization

/// Highlights requests on several workers, taking them in the order given, so the caller's priority order
/// (visible files, then nearby files, then the rest) is the order work starts.
///
/// Each worker owns one ``Highlighter``, so its parser and query cursor are reused across files. Results
/// stream back as each file finishes. Cancelling the task that iterates the stream cancels the workers, and
/// a file in progress stops at Tree-sitter's next progress callback.
///
/// Workers run on ``HighlightExecutor``, never on Swift's cooperative pool, and yield after each file. Every
/// call shares the executor's threads, so streams that run at once take turns instead of adding threads.
enum HighlightPool {
  /// One worker per performance core. Efficiency cores made the first file arrive 13 to 28 ms later in the
  /// spike, without making the whole changeset faster.
  static let defaultWidth: Int = {
    var cores: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0, cores > 0 {
      return Int(cores)
    }
    return ProcessInfo.processInfo.activeProcessorCount
  }()

  static func run(
    _ requests: [HighlightRequest],
    width: Int = defaultWidth,
    options: HighlightOptions = HighlightOptions(),
    registry: LanguageRegistry = .shared,
    cache: HighlightCache? = nil,
    executor: HighlightExecutor = .shared
  ) -> AsyncStream<HighlightResult> {
    let (stream, continuation) = AsyncStream<HighlightResult>.makeStream()

    // Requests that share a key are highlighted once, and each gets the result.
    var jobs: [HighlightRequest] = []
    var requestCount: [HighlightKey: Int] = [:]
    for request in requests {
      if let cached = cache?.result(for: request.key) {
        continuation.yield(cached)
        continue
      }
      if requestCount[request.key] == nil { jobs.append(request) }
      requestCount[request.key, default: 0] += 1
    }
    guard !jobs.isEmpty else {
      continuation.finish()
      return stream
    }

    let next = JobCounter()
    let task = Task.detached(priority: .userInitiated) { [jobs, requestCount] in
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<max(1, min(width, executor.threadCount, jobs.count)) {
          group.addTask(executorPreference: executor) {
            let highlighter = Highlighter(registry: registry)
            while !Task.isCancelled {
              let index = next.take()
              guard index < jobs.count else { return }
              // A file runs without suspending, so the thread's CPU clock covers exactly its work.
              guard let result = highlighter.result(for: jobs[index], options: options) else { return }
              cache?.store(result)
              for _ in 0..<requestCount[result.key, default: 1] {
                continuation.yield(result)
              }
              // Let workers of other streams have the thread before the next file.
              await Task.yield()
            }
          }
        }
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in task.cancel() }
    return stream
  }
}

/// Hands out job indices in order to every worker.
private final class JobCounter: Sendable {
  private let value = Atomic<Int>(0)

  func take() -> Int {
    value.add(1, ordering: .relaxed).oldValue
  }
}

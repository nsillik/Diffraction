import Foundation
import Synchronization

/// A fixed set of threads that every highlight worker runs on, shared by every call to `highlight`.
///
/// A worker holds its thread for up to a second per file, without suspending. On Swift's cooperative
/// pool, two streams of workers held every thread at their priority, and unrelated `.userInitiated` tasks
/// waited for seconds. On these threads, highlighting can never take a cooperative thread, and the thread
/// count caps highlighting across the process however many streams run.
///
/// Workers yield after each file, so streams that run at once take turns, file by file.
final class HighlightExecutor: TaskExecutor, @unchecked Sendable {
  /// One thread per performance core, shared by the whole process.
  static let shared = HighlightExecutor(threadCount: HighlightPool.defaultWidth, name: "Highlighting")

  let threadCount: Int
  // `@unchecked Sendable`: the queue is only touched while `condition` is locked.
  private let condition = NSCondition()
  private var queue: [UnownedJob] = []
  private let running = Atomic<Int>(0)
  private let completed = Atomic<Int>(0)

  /// Starts the threads. They and the executor live for the whole process, because each thread holds it.
  init(threadCount: Int, name: String) {
    self.threadCount = max(1, threadCount)
    for index in 0..<self.threadCount {
      let thread = Thread { self.serve() }
      thread.name = "\(name) \(index + 1)"
      thread.qualityOfService = .userInitiated
      // Grammar code recurses on deeply nested input, so give it more than the default 512 KB.
      thread.stackSize = 8 << 20
      thread.start()
    }
  }

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    condition.lock()
    queue.append(job)
    condition.signal()
    condition.unlock()
  }

  /// Jobs running now, for tests that check workers stop.
  var runningJobs: Int { running.load(ordering: .relaxed) }
  /// Jobs run so far. A job is a worker's run up to its next suspension, which covers one file.
  var completedJobs: Int { completed.load(ordering: .relaxed) }

  private func serve() {
    while true {
      condition.lock()
      while queue.isEmpty { condition.wait() }
      let job = queue.removeFirst()
      condition.unlock()
      running.add(1, ordering: .relaxed)
      job.runSynchronously(on: asUnownedTaskExecutor())
      running.subtract(1, ordering: .relaxed)
      completed.add(1, ordering: .relaxed)
    }
  }
}

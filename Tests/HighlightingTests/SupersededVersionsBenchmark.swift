import Darwin
import Dependencies
import Foundation
import Git
import Testing

@testable import Highlighting

/// Memory under a writer that never stops, through the live refresher, content client, and highlighter, as
/// a window uses them. Runs only when `DIFFRACTION_MEMORY_BENCH_SECONDS` is set; pass it to `xcodebuild` as
/// `TEST_RUNNER_DIFFRACTION_MEMORY_BENCH_SECONDS`.
@Suite struct SupersededVersionsBenchmark {
  static let seconds = ProcessInfo.processInfo.environment["DIFFRACTION_MEMORY_BENCH_SECONDS"].flatMap(Int.init)

  /// The process's physical footprint, as Activity Monitor's Memory column shows it.
  static func footprint() -> Int {
    var usage = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &usage) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? Int(usage.ri_phys_footprint) : 0
  }

  @Test(.enabled(if: SupersededVersionsBenchmark.seconds != nil, "Set DIFFRACTION_MEMORY_BENCH_SECONDS"))
  func continuousWriter() async throws {
    let seconds = try #require(SupersededVersionsBenchmark.seconds)
    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("memory-bench-\(UUID().uuidString)")
    let path = root.appendingPathComponent("repo").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let git = Git(
      executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin",
      additionalEnvironment: [
        "HOME": root.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "B", "GIT_AUTHOR_EMAIL": "b@example.com", "GIT_COMMITTER_NAME": "B",
        "GIT_COMMITTER_EMAIL": "b@example.com",
      ])
    _ = try await git.output(["init", "-q", "-b", "main"], in: path)
    // 20 Swift files of 250 lines, about 5,000 rows, as in Track B's run.
    func text(_ file: Int, _ version: Int) -> String {
      (0..<250).map { "let value\(file)_\($0) = \($0 == 10 ? version : $0) // padding to a realistic width" }
        .joined(separator: "\n") + "\n"
    }
    for file in 0..<20 { try Data(text(file, 0).utf8).write(to: URL(fileURLWithPath: path + "/f\(file).swift")) }
    _ = try await git.output(["add", "-A"], in: path)
    _ = try await git.output(["commit", "-q", "-m", "base"], in: path)
    for file in 0..<20 { try Data(text(file, 1).utf8).write(to: URL(fileURLWithPath: path + "/f\(file).swift")) }

    try await withDependencies {
      $0.tools = .processEnvironment(overrides: { [:] })
      $0.repositoryWatcher = .liveValue
    } operation: {
      let repository = try await git.locateRepository(at: path)
      let diff = DiffClient.liveValue
      let highlighter = HighlightClient.liveValue
      let refresher = RefreshClient.liveValue.refresher(repository, .workingTree)
      var document = try await diff.document(repository, .workingTree, nil)

      /// What a window does with each document: load every text side, and highlight the new ones.
      func show(_ document: DiffDocument) async throws {
        var requests: [HighlightRequest] = []
        for file in document.files where file.hunks.isEmpty == false {
          for side in DiffSide.allCases where file.side(side)?.blob != nil {
            let content = try await diff.content(
              repository, ContentRequest(comparison: document.comparison, file: file, side: side))
            if side == .new {
              requests.append(HighlightRequest(content: content, language: highlighter.language(file.path, nil)))
            }
          }
        }
        for await _ in highlighter.highlight(requests) {}
      }
      try await show(document)

      let file = path + "/f0.swift"
      let writer = Task.detached {
        var version = 2
        while !Task.isCancelled {
          try? Data(text(0, version).utf8).write(to: URL(fileURLWithPath: file))
          version += 1
          try? await Task.sleep(for: .milliseconds(5))
        }
      }
      defer { writer.cancel() }

      let start = ContinuousClock.now
      var nextSample = start
      var refreshes = 0
      var samples: [String] = []
      while start.duration(to: .now) < .seconds(seconds) {
        guard let update = try? await refresher.next(after: document) else { continue }
        document = update.document
        refreshes += 1
        try? await show(document)
        if ContinuousClock.now >= nextSample {
          samples.append("\(Int(start.duration(to: .now).components.seconds))s \(Self.footprint() >> 20) MB")
          nextSample = nextSample + .seconds(30)
        }
      }
      writer.cancel()
      samples.append("end \(Self.footprint() >> 20) MB")
      print("MEMORY-BENCH \(refreshes) refreshes in \(seconds) s: " + samples.joined(separator: ", "))
    }
  }
}

import Foundation
import Testing

@testable import Git

/// Times document loads on a real repository. Runs only when `DIFFRACTION_BENCH_REPO` names one, with
/// `DIFFRACTION_BENCH_REVISIONS` as comma-separated revisions; `working-tree` means the working tree.
/// Pass them to `xcodebuild` with a `TEST_RUNNER_` prefix.
@Suite struct DocumentLoadBenchmark {
  static let repository = ProcessInfo.processInfo.environment["DIFFRACTION_BENCH_REPO"]

  @Test(.enabled(if: DocumentLoadBenchmark.repository != nil, "Set DIFFRACTION_BENCH_REPO to run"))
  func timeLoads() async throws {
    let path = try #require(DocumentLoadBenchmark.repository)
    let revisions = (ProcessInfo.processInfo.environment["DIFFRACTION_BENCH_REVISIONS"] ?? "working-tree")
      .split(separator: ",").map(String.init)
    let git = Git(executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin", lfsPointerFilter: TestRepository.cliPath)
    let repository = try await git.locateRepository(at: path)
    let before = try RepositorySnapshot(of: repository.gitDirectory)
    for revision in revisions {
      let comparison: Comparison = revision == "working-tree" ? .workingTree : .revision(revision)
      var runs: [DocumentLoadTimings] = []
      var document: DiffDocument?
      for _ in 0..<7 {
        let (loaded, timings) = try await git.loadDocumentWithTimings(comparison, in: repository)
        runs.append(timings)
        document = loaded
      }
      let median = runs.sorted { $0.total < $1.total }[runs.count / 2]
      let rows = document?.lineRowCount ?? 0
      print("BENCH \(revision): \(rows) diff lines, \(document?.files.count ?? 0) files, median of 7: \(median)")
    }
    let after = try RepositorySnapshot(of: repository.gitDirectory)
    #expect(after.differences(from: before) == [])
  }
}

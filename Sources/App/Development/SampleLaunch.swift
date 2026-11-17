import AppKit
import Dependencies
import DiffViewer
import Foundation
import Git
import Highlighting
import ReviewStore

/// Runs the app against a sample document instead of git, for development before the live diff client
/// exists and for measurements.
///
/// Set `DIFFRACTION_SAMPLE` in the environment, or pass `-DiffractionSample <value>` as launch arguments:
///
/// | Value | Document |
/// |---|---|
/// | `sample` | ``SampleDiff``, a small real working-tree diff. |
/// | `synthetic:<lines>` | A generated diff of about that many lines, such as `synthetic:100000`. |
/// | `edits:<lines>` | Like `synthetic`, but each added line paired with a removed one is a small edit of it, so every pair has word-level highlights. |
/// | `long` | One generated file of very long lines. |
///
/// Every window shows the sample, whatever repository it opens, and a bare launch opens one window for it
/// instead of the open panel. Highlighting uses the pattern-based preview highlighter.
nonisolated enum SampleLaunch: Equatable, Sendable {
  case sample
  case synthetic(lines: Int)
  case edits(lines: Int)
  case longLines

  static let current: SampleLaunch? = {
    let arguments = ProcessInfo.processInfo.arguments
    let value =
      arguments.firstIndex(of: "-DiffractionSample").flatMap { index in
        arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
      } ?? ProcessInfo.processInfo.environment["DIFFRACTION_SAMPLE"]
    return value.flatMap { SampleLaunch($0) }
  }()

  init?(_ value: String) {
    switch value {
    case "sample", "1", "YES": self = .sample
    case "long": self = .longLines
    default:
      if value.hasPrefix("edits:"), let lines = Int(value.dropFirst("edits:".count)), lines > 0 {
        self = .edits(lines: lines)
        return
      }
      guard value.hasPrefix("synthetic:"), let lines = Int(value.dropFirst("synthetic:".count)), lines > 0 else {
        return nil
      }
      self = .synthetic(lines: lines)
    }
  }

  /// Where `-DiffractionBenchmark <path>` asks for measurements to be written. With a sample launch, the
  /// app measures the diff view on the sample (see ``DiffViewBenchmark``), writes JSON, and quits.
  static let benchmarkOutput: String? = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "-DiffractionBenchmark"), arguments.indices.contains(index + 1) else {
      return nil
    }
    return arguments[index + 1]
  }()

  /// A repository to open at a bare launch, from `-DiffractionOpen <path>`, so development runs never send a
  /// URL that another running copy of the app could receive.
  static let repositoryToOpen: String? = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "-DiffractionOpen"), arguments.indices.contains(index + 1) else {
      return nil
    }
    return arguments[index + 1]
  }()

  /// What `-DiffractionOpen` compares: the working tree, or `-DiffractionRevision <rev>`, in git's syntax.
  static let comparisonToOpen: Comparison = {
    let arguments = ProcessInfo.processInfo.arguments
    guard let index = arguments.firstIndex(of: "-DiffractionRevision"), arguments.indices.contains(index + 1) else {
      return .workingTree
    }
    return .revision(arguments[index + 1])
  }()

  @MainActor
  static func runBenchmark(writingTo path: String) async {
    @Dependency(\.diff) var diff
    @Dependency(\.git) var git
    do {
      let repository = try await git.locateRepository("/Benchmark")
      var document = try await diff.document(repository, .workingTree, nil)
      // `-DiffractionLayout unified` measures the unified layout.
      let arguments = ProcessInfo.processInfo.arguments
      if let index = arguments.firstIndex(of: "-DiffractionLayout"), arguments.indices.contains(index + 1),
        arguments[index + 1] == "unified"
      {
        document = document.laidOut(.unified).document
      }
      let results = await DiffViewBenchmark.run(document: document, repository: repository)
      let data = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
      try data.write(to: URL(fileURLWithPath: path))
    } catch {
      FileHandle.standardError.write(Data("Benchmark failed: \(error)\n".utf8))
    }
    NSApp.terminate(nil)
  }

  /// The folder name the sample window is titled with.
  var windowPath: String {
    switch self {
    case .sample: "/Sample"
    case let .synthetic(lines): "/Synthetic \(lines.formatted()) lines"
    case let .edits(lines): "/Edits \(lines.formatted()) lines"
    case .longLines: "/Long lines"
    }
  }

  func prepare(_ dependencies: inout DependencyValues) {
    switch self {
    case .sample:
      dependencies.diff = .sample
    case let .synthetic(lines):
      dependencies.diff = SyntheticDiff(lines: lines, longLines: false).client
    case let .edits(lines):
      dependencies.diff = SyntheticDiff(lines: lines, longLines: false, similarEdits: true).client
    case .longLines:
      dependencies.diff = SyntheticDiff(lines: 1_000, longLines: true).client
    }
    dependencies.highlighter = .preview
    // Comments on a sample go to a store of their own, unless `DIFFRACTION_STORE` names one.
    if ProcessInfo.processInfo.environment["DIFFRACTION_STORE"] == nil {
      let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("DiffractionSampleStore")
      dependencies.reviewStore = ReviewStoreConnection(location: StoreLocation(directory: folder), role: .app)
    }
    // A sample never changes, and its folder is not a repository to watch.
    dependencies.refresh = RefreshClient.previewValue
    // Any folder stands in for a repository, so no git runs.
    dependencies.git = GitClient(
      locateRepository: { path in
        Repository(
          topLevel: path, gitDirectory: path + "/.git", commonDirectory: path + "/.git",
          head: .branch("main", commit: nil), disablesFSMonitor: true)
      },
      changedFiles: { _, _ in [] })
  }
}

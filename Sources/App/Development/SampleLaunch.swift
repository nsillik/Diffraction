import Dependencies
import Foundation
import Git
import Highlighting

/// Runs the app against a sample document instead of git, for development before the live diff client
/// exists and for measurements.
///
/// Set `DIFFRACTION_SAMPLE` in the environment, or pass `-DiffractionSample <value>` as launch arguments:
///
/// | Value | Document |
/// |---|---|
/// | `sample` | ``SampleDiff``, a small real working-tree diff. |
/// | `synthetic:<lines>` | A generated diff of about that many lines, such as `synthetic:100000`. |
/// | `long` | One generated file of very long lines. |
///
/// Every window shows the sample, whatever repository it opens, and a bare launch opens one window for it
/// instead of the open panel. Highlighting uses the pattern-based preview highlighter.
nonisolated enum SampleLaunch: Equatable, Sendable {
  case sample
  case synthetic(lines: Int)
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
      guard value.hasPrefix("synthetic:"), let lines = Int(value.dropFirst("synthetic:".count)), lines > 0 else {
        return nil
      }
      self = .synthetic(lines: lines)
    }
  }

  /// The folder name the sample window is titled with.
  var windowPath: String {
    switch self {
    case .sample: "/Sample"
    case let .synthetic(lines): "/Synthetic \(lines.formatted()) lines"
    case .longLines: "/Long lines"
    }
  }

  func prepare(_ dependencies: inout DependencyValues) {
    switch self {
    case .sample:
      dependencies.diff = .sample
    case let .synthetic(lines):
      dependencies.diff = SyntheticDiff(lines: lines, longLines: false).client
    case .longLines:
      dependencies.diff = SyntheticDiff(lines: 1_000, longLines: true).client
    }
    dependencies.highlighter = .preview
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

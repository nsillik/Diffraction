import Foundation

/// Puts the `diffraction` CLI on `PATH` by symlinking the copy inside the app bundle.
///
/// The link goes in `~/.local/bin`, which needs no administrator rights and is where Claude Code's own
/// installer puts `claude`. The link follows the app, so an app update updates the CLI.
nonisolated struct CommandLineToolInstaller: Sendable {
  var bundledTool: URL
  var installDirectory: URL

  static var standard: CommandLineToolInstaller {
    CommandLineToolInstaller(
      bundledTool: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/diffraction"),
      installDirectory: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin", isDirectory: true)
    )
  }

  var link: URL { installDirectory.appendingPathComponent("diffraction") }

  enum Status: Equatable {
    case notInstalled
    case installed
    /// A link exists but points at another copy, such as a different build.
    case linkedElsewhere(String)
    /// Something other than a symlink is in the way.
    case blocked
  }

  enum Failure: Error, LocalizedError {
    case missingBundledTool(String)
    case blocked(String)
    case fileSystem(String)

    var errorDescription: String? {
      switch self {
      case let .missingBundledTool(path): "The command line tool is missing from the app bundle at \(path)."
      case let .blocked(path): "\(path) already exists and is not a link, so Diffraction left it alone."
      case let .fileSystem(message): message
      }
    }
  }

  var status: Status {
    let manager = FileManager.default
    guard let destination = try? manager.destinationOfSymbolicLink(atPath: link.path) else {
      return manager.fileExists(atPath: link.path) ? .blocked : .notInstalled
    }
    let resolved = URL(fileURLWithPath: destination, relativeTo: installDirectory).standardizedFileURL.path
    return resolved == bundledTool.standardizedFileURL.path ? .installed : .linkedElsewhere(resolved)
  }

  /// Creates or replaces the link. An existing file that is not a link is never replaced.
  func install() throws(Failure) {
    let manager = FileManager.default
    guard manager.isExecutableFile(atPath: bundledTool.path) else { throw .missingBundledTool(bundledTool.path) }
    if status == .blocked { throw .blocked(link.path) }
    do {
      try manager.createDirectory(at: installDirectory, withIntermediateDirectories: true)
      if (try? manager.destinationOfSymbolicLink(atPath: link.path)) != nil {
        try manager.removeItem(at: link)
      }
      try manager.createSymbolicLink(at: link, withDestinationURL: bundledTool)
    } catch {
      throw .fileSystem(error.localizedDescription)
    }
  }

  /// The shell line that puts the install directory on `PATH`.
  var pathExportLine: String {
    let home = NSHomeDirectory()
    let directory = installDirectory.path.hasPrefix(home + "/")
      ? "$HOME" + installDirectory.path.dropFirst(home.count) : installDirectory.path
    return "export PATH=\"\(directory):$PATH\""
  }
}

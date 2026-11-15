import AppKit
import Foundation
import Git
import ReviewStore

/// `diffraction`: opens a repository in the Diffraction app, and later serves reviews and MCP.
///
/// The CLI links Git and ReviewStore, never DiffViewer, and works when the app is not running.

let usage = """
  Usage: diffraction [path]
         diffraction --version
         diffraction --help

  Opens the git repository containing path (default: the current directory) in Diffraction,
  showing the working tree against HEAD. Diffraction starts if it is not running.

  These subcommands are reserved and arrive in later milestones:
    review, thread, reply, addressed, mcp, setup
  To open a folder with one of those names, write it as a path, such as ./review.
  """

/// Subcommands planned in docs/agentic-features.md. A bare word with one of these names is never a path.
let reservedSubcommands: Set<String> = [
  "review", "thread", "reply", "addressed", "mcp", "setup",
  // Run by git, never by hand; see LFSPointerFilter.
  LFSPointerFilter.subcommand,
]

enum ExitCode: Int32 {
  case success = 0
  case failure = 1
  case usage = 2
}

func fail(_ message: String, code: ExitCode = .failure) -> Never {
  FileHandle.standardError.write(Data("diffraction: \(message)\n".utf8))
  exit(code.rawValue)
}

/// The real path of this executable, with symlinks such as `~/.local/bin/diffraction` resolved.
func executablePath() -> String? {
  var size: UInt32 = 0
  _NSGetExecutablePath(nil, &size)
  var buffer = [CChar](repeating: 0, count: Int(size))
  guard _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}

/// The app bundle this CLI ships inside, at `Diffraction.app/Contents/Helpers/diffraction`.
func enclosingApp() -> URL? {
  guard let path = executablePath() else { return nil }
  let app = URL(fileURLWithPath: path)
    .deletingLastPathComponent()  // Helpers
    .deletingLastPathComponent()  // Contents
    .deletingLastPathComponent()  // Diffraction.app
  guard app.pathExtension == "app", Bundle(url: app)?.bundleIdentifier != nil else { return nil }
  return app
}

/// The app to hand off to: the bundle around this CLI, so a development build talks to its own app,
/// or else the installed copy that Launch Services knows.
func diffractionApp() -> URL? {
  enclosingApp() ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.diffraction.Diffraction")
}

func printVersion() {
  guard let app = enclosingApp(), let info = Bundle(url: app)?.infoDictionary else {
    print("diffraction (development build, not inside Diffraction.app)")
    return
  }
  let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
  let build = info["CFBundleVersion"] as? String ?? "unknown"
  print("diffraction \(version) (\(build))")
}

func openRepository(at path: String) async {
  let tools = await ToolsClient.processEnvironment(overrides: { [:] }).environment()
  let repository: Repository
  do {
    repository = try await Git(tools: tools).locateRepository(at: path)
  } catch {
    fail(error.errorDescription ?? "\(error)")
  }

  // The token tells the app that the user ran this command, so it opens without asking for trust.
  let token: String
  do {
    token = try Handoff.standard.issue(for: repository.topLevel)
  } catch {
    fail(error.errorDescription ?? "\(error)")
  }
  let url = DiffractionURL.url(
    for: DiffRequest(repositoryPath: repository.topLevel, comparison: .workingTree, handoffToken: token))

  guard let app = diffractionApp() else {
    fail("Diffraction.app was not found. Run the copy of diffraction inside Diffraction.app/Contents/Helpers.")
  }
  let configuration = NSWorkspace.OpenConfiguration()
  configuration.activates = true
  do {
    _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
  } catch {
    fail("Could not open Diffraction at \(app.path): \(error.localizedDescription)")
  }
}

var arguments = Array(CommandLine.arguments.dropFirst())
var path: String?
while let argument = arguments.first {
  arguments.removeFirst()
  switch argument {
  case LFSPointerFilter.subcommand where path == nil && arguments.isEmpty && isatty(STDIN_FILENO) == 0:
    // Hidden: git runs this as its LFS clean filter during working-tree diffs (see LFSPointerFilter).
    do {
      try LFSPointerFilter.serve()
      exit(ExitCode.success.rawValue)
    } catch {
      fail("lfs-pointer-filter: \(error)")
    }
  case "-h", "--help", "help":
    print(usage)
    exit(ExitCode.success.rawValue)
  case "-v", "--version":
    printVersion()
    exit(ExitCode.success.rawValue)
  case "--":
    guard path == nil, arguments.count <= 1 else { fail("Expected at most one path.\n\n\(usage)", code: .usage) }
    path = arguments.first
    arguments.removeAll()
  case let option where option.hasPrefix("-"):
    fail("Unknown option \(option).\n\n\(usage)", code: .usage)
  case let word where path == nil && reservedSubcommands.contains(word):
    fail("`diffraction \(word)` is not available yet. To open a folder named \(word), use ./\(word).")
  default:
    guard path == nil else { fail("Expected at most one path.\n\n\(usage)", code: .usage) }
    path = argument
  }
}

await openRepository(at: path ?? FileManager.default.currentDirectoryPath)

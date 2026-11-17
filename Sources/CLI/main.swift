import AgentInterface
import AppKit
import Foundation
import Git
import ReviewStore

/// `diffraction`: opens a repository in the Diffraction app, and later serves reviews and MCP.
///
/// The CLI links Git and ReviewStore, never DiffViewer, and works when the app is not running.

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

/// The app's version and build, or nil for a development CLI outside an app.
func appVersion() -> String? {
  guard let app = enclosingApp(), let info = Bundle(url: app)?.infoDictionary else { return nil }
  let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
  let build = info["CFBundleVersion"] as? String ?? "unknown"
  return "\(version) (\(build))"
}

func printVersion() {
  guard let version = appVersion() else {
    print("diffraction (development build, not inside Diffraction.app)")
    return
  }
  print("diffraction \(version)")
}

/// The review commands and the MCP server: `review`, `thread`, `reply`, `addressed`, and `mcp`.
func runAgentCommand(_ arguments: [String]) async -> Never {
  if arguments.contains("--help") || arguments.contains("-h") {
    print(AgentCommand.usage)
    exit(ExitCode.success.rawValue)
  }
  let command: AgentCommand
  do {
    command = try AgentCommand.parse(arguments)
  } catch {
    fail("\(error.errorDescription ?? "\(error)")\n\n\(AgentCommand.usage)", code: .usage)
  }
  let tools = await ToolsClient.processEnvironment(overrides: { [:] }).environment()
  let environment = ProcessInfo.processInfo.environment
  // Claude Code tells its MCP servers and shell commands which session they serve.
  // They also export the session's inbox socket, which a first reader records so later rounds can be pushed.
  let session = environment["CLAUDE_CODE_SESSION_ID"].flatMap { $0.isEmpty ? nil : $0 }
  let reviews = AgentReviews(
    connection: ReviewStoreConnection(location: .standard, role: .client), git: try? Git(tools: tools),
    workingDirectory: FileManager.default.currentDirectoryPath, participant: .agent(session: session),
    session: SessionEnvironment(environment: environment))

  if command == .mcp {
    ParentWatch.exitWhenParentExits()
    var configuration = MCPServer.Configuration()
    configuration.version = appVersion() ?? "development"
    configuration.instructions = ReviewTools.instructions
    configuration.modern = environment["DIFFRACTION_MCP_MODERN"] == "1"
    await MCPServer(configuration: configuration, provider: ReviewTools(reviews: reviews)).serve()
    exit(ExitCode.success.rawValue)
  }

  let result = await reviews.run(command) {
    // Read one byte past the limit, so an over-long reply is refused rather than cut.
    let data = (try? FileHandle.standardInput.read(upToCount: ReviewStore.maximumBodyBytes + 1)) ?? nil
    return String(decoding: data ?? Data(), as: UTF8.self)
  }
  if !result.output.isEmpty { print(result.output) }
  if let error = result.error { FileHandle.standardError.write(Data("diffraction: \(error)\n".utf8)) }
  exit(result.exitCode)
}

func openRepository(at path: String, comparison: Comparison, guessedRevision: Bool) async {
  let tools = await ToolsClient.processEnvironment(overrides: { [:] }).environment()
  let git: Git
  let repository: Repository
  do {
    git = try Git(tools: tools)
    repository = try await git.locateRepository(at: path)
  } catch {
    fail(error.errorDescription ?? "\(error)")
  }

  // Check the revision here, so a typo fails in the terminal with a non-zero status rather than only in the
  // window. This is one rev-parse per side, which writes nothing; the app resolves the revision again.
  if case let .revision(revision) = comparison {
    let unresolved: [String]
    do {
      unresolved = try await git.unresolvedSides(of: revision, in: repository)
    } catch {
      fail(error.errorDescription ?? "\(error)")
    }
    if !unresolved.isEmpty {
      if guessedRevision {
        fail("\(revision) is neither a file or folder nor a revision in \(repository.name).")
      }
      let names = unresolved.map { "“\($0)”" }.joined(separator: " and ")
      fail("\(names) \(unresolved.count == 1 ? "does" : "do") not name a commit in \(repository.name).")
    }
  }

  // The token tells the app that the user ran this command, so it opens without asking for trust. Run by a
  // Claude Code session, it also names that session, so the review is pushed back to it. The session goes
  // only in the token file, never in the URL.
  let token: String
  do {
    token = try Handoff.standard.issue(
      for: repository.topLevel, session: SessionEnvironment(environment: ProcessInfo.processInfo.environment))
  } catch {
    fail(error.errorDescription ?? "\(error)")
  }
  let url = DiffractionURL.url(
    for: DiffRequest(repositoryPath: repository.topLevel, comparison: comparison, handoffToken: token))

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

let setupUsage = """
  Usage: diffraction setup claude [--dry-run] [--yes]

  Sets up Claude Code for Diffraction: registers the diffraction MCP server for all your projects, and
  allows its tools and the diffraction review commands, so Claude Code does not ask each time.

  It shows what it will change first, and changes nothing that is already set up.
    --dry-run   Show what would change, and change nothing.
    --yes       Change without asking. Without it, setup asks in a terminal and refuses elsewhere.
  """

/// `diffraction setup claude`.
func runSetup(_ arguments: [String]) async -> Never {
  let flags = Set(arguments.dropFirst(2))
  if flags.contains("--help") || flags.contains("-h") {
    print(setupUsage)
    exit(ExitCode.success.rawValue)
  }
  guard arguments.count >= 2, arguments[1] == "claude", flags.isSubset(of: ["--dry-run", "--yes"]) else {
    fail("Use: diffraction setup claude [--dry-run] [--yes]\n\n\(setupUsage)", code: .usage)
  }
  let tools = await ToolsClient.processEnvironment(overrides: { [:] }).environment()
  guard let claude = try? tools.require(.claude).path else { fail(SetupError.claudeNotFound.errorDescription ?? "") }
  guard let executable = executablePath() else { fail("Could not find this diffraction's own path.") }
  let environment = ProcessInfo.processInfo.environment
  // HOME decides whose configuration changes, so a temporary one keeps a test away from the real one.
  let home = URL(fileURLWithPath: environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory())
  // The link in ~/.local/bin follows the app through updates, so it is registered when it is this CLI.
  let link = home.appendingPathComponent(".local/bin/diffraction").path
  let linked = realpath(link, nil).map { resolved in
    defer { free(resolved) }
    return String(cString: resolved)
  }
  let command = linked == executable ? link : executable
  // Claude Code keeps its configuration in CLAUDE_CONFIG_DIR when that is set, so setup reads and writes
  // there too, and `claude mcp add` inherits it.
  let locations = ClaudeSetup.Locations(home: home, configDirectory: environment["CLAUDE_CONFIG_DIR"])
  let setup = ClaudeSetup(locations: locations, command: command) { arguments in
    let output = try await Subprocess.run(executable: claude, arguments: arguments, environment: environment)
    return (
      output.status,
      String(decoding: output.standardOutput, as: UTF8.self) + output.standardErrorText
    )
  }

  do {
    let plan = try setup.plan()
    print(setup.describe(plan))
    guard !plan.isEmpty, !flags.contains("--dry-run") else { exit(ExitCode.success.rawValue) }
    if !flags.contains("--yes") {
      guard isatty(STDIN_FILENO) != 0 else {
        fail("Not a terminal, so nothing was changed. Run again with --yes to make these changes.", code: .usage)
      }
      FileHandle.standardOutput.write(Data("Make these changes? [y/N] ".utf8))
      guard let answer = readLine(), ["y", "yes"].contains(answer.lowercased()) else {
        print("Nothing was changed.")
        exit(ExitCode.success.rawValue)
      }
    }
    try await setup.apply(plan)
    print("Done. Restart running Claude Code sessions so they load the diffraction tools.")
    exit(ExitCode.success.rawValue)
  } catch {
    fail(error.errorDescription ?? "\(error)")
  }
}

let arguments = Array(CommandLine.arguments.dropFirst())

// Hidden: git runs this as its LFS clean filter during working-tree diffs (see LFSPointerFilter). By hand,
// from a terminal, the word is reserved instead.
if arguments == [LFSPointerFilter.subcommand], isatty(STDIN_FILENO) == 0 {
  do {
    try LFSPointerFilter.serve()
    exit(ExitCode.success.rawValue)
  } catch {
    fail("lfs-pointer-filter: \(error)")
  }
}

if let first = arguments.first, AgentCommand.words.contains(first) {
  await runAgentCommand(arguments)
}
if arguments.first == "setup" {
  await runSetup(arguments)
}

let command: LaunchCommand
do {
  command = try LaunchArguments.parse(arguments) { FileManager.default.fileExists(atPath: $0) }
} catch .reservedSubcommand(let word) {
  fail(LaunchArgumentsError.reservedSubcommand(word).errorDescription ?? "")
} catch {
  fail("\(error.errorDescription ?? "\(error)")\n\n\(LaunchArguments.usage)", code: .usage)
}

switch command {
case .help:
  print(LaunchArguments.usage)
case .version:
  printVersion()
case let .open(path, comparison, guessedRevision):
  // The revision is passed to the app as it is, after a check that each side names a commit.
  await openRepository(at: path, comparison: comparison, guessedRevision: guessedRevision)
}

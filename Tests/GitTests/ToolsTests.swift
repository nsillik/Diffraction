import Dependencies
import Foundation
import Testing

@testable import Git

@Suite struct ToolResolutionTests {
  let home = "/Users/test"

  @Test func overrideWins() {
    let result = ToolLocator.resolve(
      .gh, override: "~/tools/gh", searchPath: ["/opt/homebrew/bin"], home: home,
      isExecutable: { $0 == "/Users/test/tools/gh" || $0 == "/opt/homebrew/bin/gh" })

    #expect(result == .success(ResolvedTool(tool: .gh, path: "/Users/test/tools/gh", source: .override)))
  }

  @Test func overrideThatIsNotExecutableNamesTheTool() throws {
    let result = ToolLocator.resolve(
      .claude, override: "/nope/claude", searchPath: ["/opt/homebrew/bin"], home: home,
      isExecutable: { _ in false })

    #expect(result == .failure(.overrideNotExecutable(.claude, path: "/nope/claude")))
    let message = try #require(result.failureMessage)
    #expect(message.contains("claude"))
  }

  @Test func blankOverrideIsIgnored() {
    let result = ToolLocator.resolve(
      .git, override: "  ", searchPath: ["/usr/bin"], home: home, isExecutable: { $0 == "/usr/bin/git" })

    #expect(result == .success(ResolvedTool(tool: .git, path: "/usr/bin/git", source: .searchPath)))
  }

  @Test func searchPathOrderWins() {
    let result = ToolLocator.resolve(
      .git, override: nil, searchPath: ["/opt/homebrew/bin", "/usr/bin"], home: home,
      isExecutable: { $0 == "/usr/bin/git" || $0 == "/opt/homebrew/bin/git" })

    #expect(result == .success(ResolvedTool(tool: .git, path: "/opt/homebrew/bin/git", source: .searchPath)))
  }

  /// A GUI app's minimal PATH misses `claude` in `~/.local/bin`, so known locations are probed.
  @Test func knownLocationAfterMinimalPath() {
    let result = ToolLocator.resolve(
      .claude, override: nil, searchPath: ToolLocator.minimalPath, home: home,
      isExecutable: { $0 == "/Users/test/.local/bin/claude" })

    #expect(
      result == .success(ResolvedTool(tool: .claude, path: "/Users/test/.local/bin/claude", source: .knownLocation)))
  }

  /// Codex installs itself in `~/.local/bin` too, which a GUI app's PATH misses.
  @Test func codexIsFoundInLocalBin() {
    let result = ToolLocator.resolve(
      .codex, override: nil, searchPath: ToolLocator.minimalPath, home: home,
      isExecutable: { $0 == "/Users/test/.local/bin/codex" })

    #expect(result == .success(ResolvedTool(tool: .codex, path: "/Users/test/.local/bin/codex", source: .knownLocation)))
  }

  @Test(arguments: Tool.allCases)
  func missingToolErrorNamesTheTool(tool: Tool) throws {
    let result = ToolLocator.resolve(
      tool, override: nil, searchPath: ToolLocator.minimalPath, home: home, isExecutable: { _ in false })

    guard case let .failure(error) = result else {
      Issue.record("Expected a failure")
      return
    }
    #expect(error.tool == tool)
    #expect(error.errorDescription?.hasPrefix("\(tool.rawValue) was not found") == true)
    #expect(error.searchedDirectories.contains("/usr/bin"))
    #expect(error.searchedDirectories.contains("/Users/test/.local/bin"))
    #expect(Set(error.searchedDirectories).count == error.searchedDirectories.count)
  }

  @Test func environmentAppendsKnownLocationsToPath() {
    let environment = ToolLocator.environment(
      searchPath: ["/usr/bin", "/bin"], pathSource: .processEnvironment, home: home, isExecutable: { _ in false })

    #expect(environment.searchPath == ["/usr/bin", "/bin"])
    #expect(environment.path.prefix(3) == ["/usr/bin", "/bin", "/opt/homebrew/bin"])
    #expect(environment.path.contains("/Users/test/.local/bin"))
    #expect(environment.path.filter { $0 == "/usr/bin" }.count == 1)
    #expect(throws: ToolError.self) { try environment.require(.gh) }
  }

  @Test func splitPathDropsEmptyAndRelativeEntries() {
    #expect(ToolLocator.splitPath("/usr/bin::bin:./x:/opt/homebrew/bin:~/bin") == ["/usr/bin", "/opt/homebrew/bin", "~/bin"])
  }

  @Test func pathOutputIgnoresShellNoise() {
    let output = "Welcome!\n__DIFFRACTION_PATH__/a:/b__DIFFRACTION_PATH__\nlast login"

    #expect(ToolLocator.parsePathOutput(output) == ["/a", "/b"])
    #expect(ToolLocator.parsePathOutput("no markers") == nil)
  }

  @Test func fishPrintsPathAsList() {
    #expect(ToolLocator.printPathCommand(shell: "/opt/homebrew/bin/fish").contains("string join"))
    #expect(ToolLocator.printPathCommand(shell: "/bin/zsh").contains("\"$PATH\""))
  }
}

@Suite struct LoginShellTests {
  /// A stand-in shell that prints noise, then runs the command it is given with a known PATH.
  @Test func readsPathFromShell() async throws {
    let shell = try makeScript("#!/bin/sh\necho 'motd noise'\nPATH=/one:/two\nshift 3\neval \"$1\"\n")

    let result = await ToolLocator.loginShellPath(shell: shell)

    #expect(result == .success(["/one", "/two"]))
  }

  @Test func shellThatHangsTimesOut() async throws {
    let shell = try makeScript("#!/bin/sh\nsleep 30\n")
    let start = ContinuousClock.now

    let result = await ToolLocator.loginShellPath(shell: shell, timeout: .milliseconds(300))

    #expect(result == .failure(.timedOut(shell: shell)))
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test func shellThatPrintsNothing() async throws {
    let shell = try makeScript("#!/bin/sh\nexit 3\n")

    #expect(await ToolLocator.loginShellPath(shell: shell) == .failure(.noPathPrinted(shell: shell, status: 3)))
  }

  private func makeScript(_ contents: String) throws -> String {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shell-\(UUID().uuidString)")
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url.path
  }
}

@Suite struct GitClientTests {
  @Test func missingGitNamesTheTool() async throws {
    let directory = NSTemporaryDirectory()
    await withDependencies {
      $0.tools = .testValue
      $0.git = .liveValue
    } operation: {
      @Dependency(\.git) var git
      do {
        _ = try await git.locateRepository(directory)
        Issue.record("Expected an error")
      } catch let GitError.tool(error) {
        #expect(error.tool == .git)
        #expect(error.errorDescription?.contains("git was not found") == true)
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }
  }
}

@Suite struct SubprocessTests {
  @Test func capturesBothStreamsWithoutDeadlock() async throws {
    // Each stream is far larger than a pipe buffer, so reading one to the end first would deadlock.
    let output = try await Subprocess.run(
      executable: "/bin/sh",
      arguments: ["-c", "head -c 1000000 /dev/zero; head -c 1000000 /dev/zero >&2; exit 7"],
      environment: [:]
    )

    #expect(output.status == 7)
    #expect(output.standardOutput.count == 1_000_000)
    #expect(output.standardError.count == 1_000_000)
  }

  @Test func missingExecutable() async {
    await #expect(throws: SubprocessError.launchFailed(executable: "/nonexistent/tool", errno: ENOENT)) {
      try await Subprocess.run(executable: "/nonexistent/tool", arguments: [], environment: [:])
    }
  }

  @Test func cancellationKillsTheChild() async throws {
    let start = ContinuousClock.now
    let task = Task {
      try await Subprocess.run(executable: "/bin/sleep", arguments: ["30"], environment: [:])
    }
    try await Task.sleep(for: .milliseconds(200))
    task.cancel()
    let output = try await task.value

    #expect(output.status == 128 + SIGTERM)
    #expect(ContinuousClock.now - start < .seconds(5))
  }
}

extension Result where Failure == ToolError {
  fileprivate var failureMessage: String? {
    if case let .failure(error) = self { return error.errorDescription }
    return nil
  }
}

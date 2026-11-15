import Foundation
import Testing

@testable import Git

@Suite struct RevisionCheckTests {
  @Test func readsRevisionsAsResolveDoes() {
    #expect(RevisionForm("HEAD~2") == .commit("HEAD~2"))
    #expect(RevisionForm("main..feature") == .range("main", "feature"))
    #expect(RevisionForm("main...feature") == .mergeBase("main", "feature"))
    #expect(RevisionForm("..feature") == .range("HEAD", "feature"))
    #expect(RevisionForm("main...") == .mergeBase("main", "HEAD"))
    #expect(RevisionForm("a..b").sides == ["a", "b"])
  }

  func repository() async throws -> TestRepository {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()
    try await repo.run("switch", "-q", "-c", "feature")
    try repo.write("a.txt", "two\n")
    try await repo.commitAll()
    try await repo.run("switch", "-q", "main")
    return repo
  }

  @Test func namesTheSidesThatAreNotCommits() async throws {
    let repo = try await repository()
    let repository = try await repo.locate()

    let check = { (revision: String) in try await repo.expectRepositoryUnchanged {
      try await repo.git.unresolvedSides(of: revision, in: repository)
    } }
    #expect(try await check("HEAD") == [])
    #expect(try await check("main..feature") == [])
    #expect(try await check("main...feature") == [])
    #expect(try await check("nosuch") == ["nosuch"])
    #expect(try await check("main..nosuch") == ["nosuch"])
    #expect(try await check("nope...nosuch") == ["nope", "nosuch"])
    // No upstream is configured.
    #expect(try await check("@{u}") == ["@{u}"])
    #expect(try await check("main feature") == ["main feature"])
    // A side that would reach git as an option is never run, and counts as unresolved.
    #expect(try await check("main..-p") == ["-p"])
  }
}

/// The built CLI fails in the terminal, with a status, when a revision or path is wrong. Only failures are
/// run here: a success would open the app.
@Suite struct CLIRevisionTests {
  struct Run {
    var status: Int32
    var error: String
  }

  func runCLI(_ arguments: [String], in directory: String, home: URL) throws -> Run {
    let cli = try #require(TestRepository.cliPath, "The scheme builds the CLI next to the test bundles")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: cli)
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": home.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
    ]
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return Run(status: process.terminationStatus, error: String(decoding: data, as: UTF8.self))
  }

  @Test func unknownRevisionsFailInTheTerminal() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()
    let name = (repo.path as NSString).lastPathComponent

    let guessed = try runCLI(["Soruces"], in: repo.path, home: repo.root)
    #expect(guessed.status == 1)
    #expect(guessed.error.contains("Soruces is neither a file or folder nor a revision in \(name)."))

    let explicit = try runCLI(["--rev", "nosuch"], in: repo.path, home: repo.root)
    #expect(explicit.status == 1)
    #expect(explicit.error.contains("“nosuch” does not name a commit in \(name)."))

    let range = try runCLI([".", "main..nosuch"], in: repo.path, home: repo.root)
    #expect(range.status == 1)
    #expect(range.error.contains("“nosuch” does not name a commit"))

    let both = try runCLI(["--rev", "nope...nosuch"], in: repo.path, home: repo.root)
    #expect(both.error.contains("“nope” and “nosuch” do not name a commit"))

    let upstream = try runCLI(["--rev", "@{u}"], in: repo.path, home: repo.root)
    #expect(upstream.status == 1)
  }

  @Test func missingPathsFailInTheTerminal() async throws {
    let repo = try await TestRepository()
    try repo.write("a.txt", "one\n")
    try await repo.commitAll()

    let missing = try runCLI(["missing-dir", "HEAD"], in: repo.path, home: repo.root)
    #expect(missing.status == 1)
    #expect(missing.error.contains("There is no folder at"))

    let forced = try runCLI(["--", "not-here"], in: repo.path, home: repo.root)
    #expect(forced.status == 1)
    #expect(forced.error.contains("There is no folder at"))
  }
}

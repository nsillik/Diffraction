import Foundation
import Git
import Testing

@testable import ReviewStore

@Suite struct LaunchArgumentsTests {
  /// Paths that exist in these tests.
  static let existing: Set<String> = [".", "src", "main", "../other", "/abs/repo"]

  func parse(_ arguments: String...) throws(LaunchArgumentsError) -> LaunchCommand {
    try LaunchArguments.parse(arguments) { LaunchArgumentsTests.existing.contains($0) }
  }

  @Test func noArgumentsOpensTheWorkingTreeHere() throws {
    #expect(try parse() == .open(path: ".", comparison: .workingTree))
  }

  @Test func aSingleExistingPathIsAPath() throws {
    #expect(try parse("src") == .open(path: "src", comparison: .workingTree))
    #expect(try parse("/abs/repo") == .open(path: "/abs/repo", comparison: .workingTree))
  }

  @Test(arguments: ["HEAD", "a1b2c3d", "HEAD~3", "main..feature", "main...feature", "origin/main", "v1.0^"])
  func aSingleWordThatIsNotAPathIsARevision(revision: String) throws {
    #expect(try parse(revision) == .open(path: ".", comparison: .revision(revision), guessedRevision: true))
  }

  @Test func aPathAndARevision() throws {
    #expect(try parse("../other", "main..feature") == .open(path: "../other", comparison: .revision("main..feature")))
    // The first word is the path even when it does not exist; opening it reports that.
    #expect(try parse("missing", "HEAD") == .open(path: "missing", comparison: .revision("HEAD")))
  }

  /// A word that names a folder is a path. `--rev` gives a revision with the same name.
  @Test func ambiguousWordsPreferThePath() throws {
    #expect(try parse("main") == .open(path: "main", comparison: .workingTree))
    #expect(try parse("--rev", "main") == .open(path: ".", comparison: .revision("main")))
    #expect(try parse("--rev=main") == .open(path: ".", comparison: .revision("main")))
    #expect(try parse("src", "--rev", "main") == .open(path: "src", comparison: .revision("main")))
  }

  /// `--` forces a path, for one that does not exist yet or that looks like a revision.
  @Test func doubleDashForcesAPath() throws {
    #expect(try parse("--", "HEAD") == .open(path: "HEAD", comparison: .workingTree))
    #expect(try parse("--", "review") == .open(path: "review", comparison: .workingTree))
    #expect(try parse("--", "HEAD", "main") == .open(path: "HEAD", comparison: .revision("main")))
  }

  @Test func staged() throws {
    #expect(try parse("--staged") == .open(path: ".", comparison: .staged))
    #expect(try parse("src", "--staged") == .open(path: "src", comparison: .staged))
    #expect(throws: LaunchArgumentsError.stagedWithRevision) { try parse("--staged", "HEAD") }
    #expect(throws: LaunchArgumentsError.stagedWithRevision) { try parse("--staged", "--rev", "HEAD") }
  }

  @Test func helpAndVersion() throws {
    #expect(try parse("--help") == .help)
    #expect(try parse("-h") == .help)
    #expect(try parse("help") == .help)
    #expect(try parse("--version") == .version)
    #expect(try parse("-v") == .version)
  }

  @Test func reservedSubcommandsStayReserved() {
    for word in ["review", "mcp", "setup", "lfs-pointer-filter"] {
      #expect(throws: LaunchArgumentsError.reservedSubcommand(word)) { try parse(word) }
    }
    // As a second word, a reserved name is a revision.
    #expect((try? parse(".", "review")) == .open(path: ".", comparison: .revision("review")))
  }

  /// Revisions beginning with `-` are rejected, as the URL parser does, so none reaches git as an option.
  @Test func rejectsBadInput() {
    #expect(throws: LaunchArgumentsError.unknownOption("-p")) { try parse("-p") }
    #expect(throws: LaunchArgumentsError.unknownOption("--output=/tmp/x")) { try parse("--output=/tmp/x") }
    #expect(throws: LaunchArgumentsError.invalidRevision("-p")) { try parse("--rev", "-p") }
    #expect(throws: LaunchArgumentsError.invalidRevision("--output=x")) { try parse("--rev=--output=x") }
    #expect(throws: LaunchArgumentsError.invalidRevision("a\nb")) { try parse("a\nb") }
    #expect(throws: LaunchArgumentsError.invalidRevision("")) { try parse("--rev=") }
    #expect(throws: LaunchArgumentsError.missingRevision) { try parse("--rev") }
    #expect(throws: LaunchArgumentsError.tooManyArguments) { try parse(".", "HEAD", "main") }
    #expect(throws: LaunchArgumentsError.tooManyArguments) { try parse(".", "HEAD", "--rev", "main") }
    #expect(throws: LaunchArgumentsError.missingPath) { try parse("--") }
    #expect(throws: LaunchArgumentsError.repeatedRevision) { try parse("--rev", "a", "--rev", "b") }
    #expect(throws: LaunchArgumentsError.repeatedRevision) { try parse("--rev=a", "--rev=b") }
  }

  /// What the CLI hands to the app round-trips through the URL scheme unchanged.
  @Test(arguments: [Comparison.workingTree, .staged, .revision("main...feature"), .revision("HEAD~2..HEAD")])
  func comparisonsSurviveTheURL(comparison: Comparison) throws {
    let request = DiffRequest(repositoryPath: "/repo", comparison: comparison, handoffToken: nil)
    #expect(try DiffractionURL.parse(DiffractionURL.url(for: request)) == .diff(request))
  }
}

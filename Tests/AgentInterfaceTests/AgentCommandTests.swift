import Testing

@testable import AgentInterface
@testable import ReviewStore

@Suite struct AgentCommandTests {
  @Test func commandsParse() throws {
    #expect(try AgentCommand.parse(["review", "show"]) == .showReview(nil, json: false))
    #expect(try AgentCommand.parse(["review", "show", "r3", "--json"]) == .showReview(ReviewID(3), json: true))
    #expect(try AgentCommand.parse(["review", "list", "--all"]) == .listReviews(all: true, json: false))
    #expect(try AgentCommand.parse(["thread", "show", "c4"]) == .showThread(CommentID(4), json: false))
    #expect(
      try AgentCommand.parse(["reply", "c4", "--addressed", "Renamed", "it."])
        == .reply(CommentID(4), body: "Renamed it.", addressed: true))
    #expect(try AgentCommand.parse(["reply", "4", "-"]) == .reply(CommentID(4), body: nil, addressed: false))
    #expect(try AgentCommand.parse(["reply", "c4", "--", "--not-a-flag"]) == .reply(CommentID(4), body: "--not-a-flag", addressed: false))
    #expect(try AgentCommand.parse(["addressed", "c1", "C2"]) == .addressed([CommentID(1), CommentID(2)]))
    #expect(try AgentCommand.parse(["mcp"]) == .mcp)
  }

  @Test(arguments: [
    ["review"], ["review", "bogus"], ["review", "show", "c3"], ["review", "show", "r1", "r2"], ["review", "list", "r1"],
    ["thread"], ["thread", "show"], ["thread", "show", "r3"], ["reply", "c1"], ["reply", "x1", "text"],
    ["addressed"], ["addressed", "c1", "nope"], ["mcp", "extra"], ["reply", "c1", "--all", "x"], ["review", "show", "--wat"],
    ["mcp", "--json"],
  ])
  func badCommandsAreUsageErrors(arguments: [String]) {
    #expect(throws: AgentCommandError.self) { try AgentCommand.parse(arguments) }
  }

  @Test func theWordsMatchTheReservedSubcommands() {
    #expect(AgentCommand.words.isSubset(of: LaunchArguments.reservedSubcommands))
  }
}

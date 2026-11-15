import Foundation
import Git
import Testing

@testable import ReviewStore

@Suite struct DiffractionURLTests {
  let token = String(repeating: "ab", count: 32)

  @Test func workingTree() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/Users/me/project"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/Users/me/project")))
  }

  @Test func staged() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/r&staged=1"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r", comparison: .staged)))
  }

  @Test func revision() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/r&rev=main...feature"))

    #expect(
      try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r", comparison: .revision("main...feature"))))
  }

  @Test func pullRequest() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/r&pr=42"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r", comparison: .pullRequest(42))))
  }

  @Test func schemeAndRouteIgnoreCase() throws {
    let url = try #require(URL(string: "Diffraction://DIFF?repo=/r"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r")))
  }

  /// `file`, `line`, and `side` arrive in a later milestone; unknown parameters are ignored, not errors.
  @Test func unknownParametersAreIgnored() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/r&file=a.swift&line=3&side=new"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r")))
  }

  @Test func repositoryPathIsStandardized() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/Users/me/project/../other/./"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/Users/me/other")))
  }

  @Test(arguments: [
    DiffRequest(repositoryPath: "/Users/me/My Project & Co/a=b+c#d%e?f"),
    DiffRequest(repositoryPath: "/tmp/ünïcødé 日本", comparison: .staged),
    DiffRequest(repositoryPath: "/r", comparison: .revision("HEAD~3..HEAD")),
    DiffRequest(repositoryPath: "/r", comparison: .revision("feature/a&b=c")),
    DiffRequest(repositoryPath: "/r", comparison: .pullRequest(7)),
    DiffRequest(repositoryPath: "/r", comparison: .workingTree, handoffToken: String(repeating: "0f", count: 32)),
  ])
  func roundTrip(request: DiffRequest) throws {
    let url = DiffractionURL.url(for: request)

    #expect(url.scheme == "diffraction")
    #expect(try DiffractionURL.parse(url) == .diff(request))
  }

  @Test func handoffToken() throws {
    let url = try #require(URL(string: "diffraction://diff?repo=/r&handoff=\(token)"))

    #expect(try DiffractionURL.parse(url) == .diff(DiffRequest(repositoryPath: "/r", handoffToken: token)))
  }

  @Test(arguments: [
    ("https://diff?repo=/r", DiffractionURLError.wrongScheme("https")),
    ("diffraction://review/1", .unknownRoute("review/1")),
    ("diffraction://diff/extra?repo=/r", .unknownRoute("diff/extra")),
    ("diffraction://diff", .missingRepository),
    ("diffraction://diff?repo=", .missingRepository),
    ("diffraction://diff?repo=relative/path", .relativeRepositoryPath("relative/path")),
    ("diffraction://diff?repo=~/project", .relativeRepositoryPath("~/project")),
    ("diffraction://diff?repo=/r&staged=1&rev=HEAD", .conflictingComparisons),
    ("diffraction://diff?repo=/r&rev=HEAD&pr=1", .conflictingComparisons),
    ("diffraction://diff?repo=/r&staged=0", .invalidValue(parameter: "staged", value: "0")),
    ("diffraction://diff?repo=/r&pr=0", .invalidValue(parameter: "pr", value: "0")),
    ("diffraction://diff?repo=/r&pr=-3", .invalidValue(parameter: "pr", value: "-3")),
    ("diffraction://diff?repo=/r&pr=abc", .invalidValue(parameter: "pr", value: "abc")),
    ("diffraction://diff?repo=/r&rev=", .invalidValue(parameter: "rev", value: "")),
    ("diffraction://diff?repo=/r&rev=--output=/tmp/x", .invalidValue(parameter: "rev", value: "--output=/tmp/x")),
    ("diffraction://diff?repo=/r&rev=a%0Ab", .invalidValue(parameter: "rev", value: "a\nb")),
    ("diffraction://diff?repo=/a&repo=/b", .repeatedParameter("repo")),
    ("diffraction://diff?repo=/r&handoff=../../etc/passwd", .invalidValue(parameter: "handoff", value: "../../etc/passwd")),
    ("diffraction://diff?repo=/r&handoff=ABCD", .invalidValue(parameter: "handoff", value: "ABCD")),
  ])
  func rejects(string: String, error: DiffractionURLError) throws {
    let url = try #require(URL(string: string))

    #expect(throws: error) { try DiffractionURL.parse(url) }
  }
}

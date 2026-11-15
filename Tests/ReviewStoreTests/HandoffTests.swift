import Foundation
import Testing

@testable import ReviewStore

@Suite struct HandoffTests {
  let directory: URL
  let handoff: Handoff

  init() {
    directory = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("HandoffTests-\(UUID().uuidString)/Handoff", isDirectory: true)
    handoff = Handoff(directory: directory)
  }

  @Test func tokenWorksOnce() throws {
    let token = try handoff.issue(for: "/Users/me/project")

    #expect(Handoff.isWellFormedToken(token))
    #expect(handoff.redeem(token, for: "/Users/me/project"))
    #expect(!handoff.redeem(token, for: "/Users/me/project"))
  }

  @Test func tokenIsBoundToItsRepository() throws {
    let token = try handoff.issue(for: "/Users/me/project")

    #expect(!handoff.redeem(token, for: "/Users/me/other"))
    // A failed redemption still uses the token up.
    #expect(!handoff.redeem(token, for: "/Users/me/project"))
  }

  @Test func tokenExpires() throws {
    let issued = Date(timeIntervalSince1970: 1_000_000)
    let token = try handoff.issue(for: "/r", now: issued)

    #expect(!handoff.redeem(token, for: "/r", now: issued.addingTimeInterval(121)))
  }

  @Test func tokenFromTheFutureIsRejected() throws {
    let issued = Date(timeIntervalSince1970: 1_000_000)
    let token = try handoff.issue(for: "/r", now: issued)

    #expect(!handoff.redeem(token, for: "/r", now: issued.addingTimeInterval(-60)))
  }

  @Test func unknownAndMalformedTokensAreRejected() throws {
    _ = try handoff.issue(for: "/r")

    #expect(!handoff.redeem(String(repeating: "0", count: 64), for: "/r"))
    #expect(!handoff.redeem("../../etc/passwd", for: "/r"))
    #expect(!handoff.redeem("", for: "/r"))
  }

  @Test func filesAreOwnerOnly() throws {
    let token = try handoff.issue(for: "/r")
    let manager = FileManager.default

    let directoryMode = try manager.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
    let fileMode = try manager.attributesOfItem(atPath: directory.appendingPathComponent(token).path)[.posixPermissions]
      as? Int
    #expect(directoryMode == 0o700)
    #expect(fileMode == 0o600)
  }

  @Test func directoryOthersCanWriteIsRefused() throws {
    let token = try handoff.issue(for: "/r")
    try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)

    #expect(!handoff.redeem(token, for: "/r"))
    #expect(throws: Handoff.Failure.unsafeDirectory(directory.path)) { try handoff.issue(for: "/r") }
  }

  @Test func symlinkedTokenIsRejected() throws {
    let real = try handoff.issue(for: "/r")
    let fake = String(repeating: "cd", count: 32)
    try FileManager.default.createSymbolicLink(
      atPath: directory.appendingPathComponent(fake).path,
      withDestinationPath: directory.appendingPathComponent(real).path)

    #expect(!handoff.redeem(fake, for: "/r"))
    #expect(handoff.redeem(real, for: "/r"))
  }
}

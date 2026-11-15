import Foundation
import Testing

@testable import Git

/// A real git repository in a temporary folder, isolated from the user's and system git config.
final class TestRepository: Sendable {
  let root: URL
  let path: String
  let git: Git

  /// A git that ignores the user's global and system config, so tests behave the same everywhere.
  static func isolatedGit(home: URL) -> Git {
    Git(
      executable: "/usr/bin/git",
      pathVariable: "/usr/bin:/bin",
      additionalEnvironment: [
        "HOME": home.path,
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
      ]
    )
  }

  /// A new folder with `git init` run in it, on branch `main`, and no commits.
  init() async throws {
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
      "DiffractionTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    // Resolve /var to /private/var, which is what git reports.
    let resolved = try #require(realpath(base.path, nil))
    defer { free(resolved) }
    let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    let repo = root.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    self.root = root
    self.path = repo.path
    self.git = TestRepository.isolatedGit(home: root)
    try await run("init", "-q", "-b", "main")
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  @discardableResult
  func run(_ arguments: String...) async throws -> String {
    try await run(arguments)
  }

  @discardableResult
  func run(_ arguments: [String], in directory: String? = nil) async throws -> String {
    let data = try await git.output(arguments, in: directory ?? path)
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func write(_ relativePath: String, _ contents: String) throws {
    let url = URL(fileURLWithPath: path).appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
  }

  func remove(_ relativePath: String) throws {
    try FileManager.default.removeItem(at: URL(fileURLWithPath: path).appendingPathComponent(relativePath))
  }

  func commitAll(_ message: String = "commit") async throws {
    try await run("add", "-A")
    try await run("commit", "-q", "-m", message)
  }

  func locate(_ relativePath: String = "") async throws -> Repository {
    try await git.locateRepository(at: URL(fileURLWithPath: path).appendingPathComponent(relativePath).path)
  }
}

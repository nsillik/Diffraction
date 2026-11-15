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
      ],
      lfsPointerFilter: cliPath
    )
  }

  /// The built CLI, which serves the LFS pointer filter. The scheme builds it next to the test bundles.
  static let cliPath: String? = {
    let path = Bundle(for: TestRepository.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("diffraction").path
    return FileManager.default.isExecutableFile(atPath: path) ? path : nil
  }()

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
    self.ownsRoot = true
    try await run("init", "-q", "-b", "main")
  }

  private let ownsRoot: Bool

  private init(root: URL, path: String, git: Git) {
    self.root = root
    self.path = path
    self.git = git
    self.ownsRoot = false
  }

  /// A linked worktree of `main`, on a new branch, sharing its temporary folder.
  static func worktree(of main: TestRepository, named name: String = "linked") async throws -> TestRepository {
    let path = main.root.appendingPathComponent(name).path
    try await main.run("worktree", "add", "-q", "-b", name, path)
    return TestRepository(root: main.root, path: path, git: main.git)
  }

  deinit {
    if ownsRoot { try? FileManager.default.removeItem(at: root) }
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

  func write(_ relativePath: String, bytes: [UInt8]) throws {
    let url = URL(fileURLWithPath: path).appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(bytes).write(to: url)
  }

  /// Loads a document, checking that `.git` is untouched.
  func load(
    _ comparison: Comparison = .workingTree,
    following previous: DiffDocument? = nil,
    cache: ContentCache = ContentCache(),
    allowing allowed: (String) -> Bool = { _ in false },
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> DiffDocument {
    try await expectRepositoryUnchanged(allowing: allowed, sourceLocation: sourceLocation) {
      let repository = try await locate()
      return try await git.loadDocument(comparison, in: repository, following: previous, cache: cache)
    }
  }

  /// Loads every text side of a document through ``Git/content(_:in:cache:)``, with an empty cache so
  /// every new working-tree side is rebuilt and checked against its blob id. Checks that `.git` is untouched.
  func loadContents(
    of document: DiffDocument,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> [ObjectID: FileContent] {
    try await expectRepositoryUnchanged(sourceLocation: sourceLocation) {
      let repository = try await locate()
      var contents: [ObjectID: FileContent] = [:]
      for file in document.files {
        guard case .text = file.content else { continue }
        for side in DiffSide.allCases where file.side(side)?.blob != nil {
          let request = ContentRequest(comparison: document.comparison, file: file, side: side)
          let content = try await git.content(request, in: repository, cache: ContentCache())
          #expect(content.id == file.side(side)?.blob, sourceLocation: sourceLocation)
          #expect(content.lineCount == file.side(side)?.lineCount, "\(file.path) \(side)", sourceLocation: sourceLocation)
          contents[content.id] = content
        }
      }
      return contents
    }
  }

  /// Loads a document and all its content, and checks the model's invariants.
  func loadChecked(
    _ comparison: Comparison = .workingTree,
    allowing allowed: (String) -> Bool = { _ in false },
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> (DiffDocument, [ObjectID: FileContent]) {
    let document = try await load(comparison, allowing: allowed, sourceLocation: sourceLocation)
    let contents = try await loadContents(of: document, sourceLocation: sourceLocation)
    #expect(document.consistencyProblems(contents: contents) == [], sourceLocation: sourceLocation)
    return (document, contents)
  }
}

import Foundation
import Git
import Testing

@testable import ReviewStore

/// A store in its own temporary folder, opened as the app opens it. The folder is removed afterwards.
final class TemporaryStore: Sendable {
  let location: StoreLocation
  let store: ReviewStore

  init() throws {
    location = StoreLocation(directory: temporaryFolder("ReviewStoreTests"))
    store = try ReviewStore.open(at: location, role: .app)
  }

  deinit {
    try? FileManager.default.removeItem(at: location.directory)
  }

  /// Another connection to the same database, as another process would open it.
  func client() throws -> ReviewStore {
    try ReviewStore.open(at: location, role: .client)
  }
}

/// A new folder name under the temporary folder. Callers remove what they create.
func temporaryFolder(_ prefix: String) -> URL {
  URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
}

extension ReviewKey {
  static let sample = ReviewKey(
    commonDirectory: "/Users/me/project/.git", worktree: "/Users/me/project", comparison: .workingTree)
}

let sampleBase = ObjectID("1111111111111111111111111111111111111111")

/// Text content with its real blob id.
func content(_ text: String) -> FileContent {
  let bytes = Array(text.utf8)
  return FileContent(id: GitHash.blobID(bytes), decoding: bytes)
}

/// Runs git with no user or system config.
func git(_ arguments: [String], environment extra: [String: String] = [:]) async throws -> String {
  var environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
  environment.merge(extra) { $1 }
  let output = try await Subprocess.run(
    executable: "/usr/bin/git", arguments: arguments, environment: environment)
  #expect(output.status == 0, "git \(arguments) failed: \(output.standardErrorText)")
  return String(decoding: output.standardOutput, as: UTF8.self)
}

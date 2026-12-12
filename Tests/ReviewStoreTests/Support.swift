import Foundation
import Git
import Testing

@testable import ReviewStore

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

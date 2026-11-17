import Dependencies
import Foundation
import ReviewStore

/// Remembers which repositories the user has opened, and redeems CLI handoff tokens.
///
/// Any web page can invoke `diffraction://`, and git loads a repository's own config. So a URL that
/// names a repository the app has not opened before needs the user's confirmation, unless it carries a
/// valid token from the CLI (see ``Handoff``). Paths are compared after resolving symlinks.
nonisolated struct RepositoryTrust: Sendable {
  var isTrusted: @Sendable (_ path: String) -> Bool
  var trust: @Sendable (_ paths: [String]) -> Void
  /// Uses up a CLI handoff token. A valid one returns what it carries, such as the Claude Code session that
  /// ran the CLI.
  var redeemHandoff: @Sendable (_ token: String, _ repositoryPath: String) -> Handoff.Grant?
}

nonisolated extension RepositoryTrust: DependencyKey {
  static var liveValue: RepositoryTrust {
    let key = "TrustedRepositories"
    let handoff = Handoff.standard
    return RepositoryTrust(
      isTrusted: { path in
        let trusted = UserDefaults.standard.stringArray(forKey: key) ?? []
        return trusted.contains(canonicalPath(path))
      },
      trust: { paths in
        var trusted = UserDefaults.standard.stringArray(forKey: key) ?? []
        for path in paths.map(canonicalPath) where !trusted.contains(path) {
          trusted.append(path)
        }
        UserDefaults.standard.set(trusted, forKey: key)
      },
      redeemHandoff: { token, path in
        handoff.redeemGrant(token, for: path)
      }
    )
  }

  static var testValue: RepositoryTrust {
    RepositoryTrust(isTrusted: { _ in false }, trust: { _ in }, redeemHandoff: { _, _ in nil })
  }
}

nonisolated extension DependencyValues {
  var repositoryTrust: RepositoryTrust {
    get { self[RepositoryTrust.self] }
    set { self[RepositoryTrust.self] = newValue }
  }
}

/// An absolute path with symlinks resolved, or the standardised path if it does not exist.
nonisolated func canonicalPath(_ path: String) -> String {
  let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
  guard let resolved = realpath(standardized, nil) else { return standardized }
  defer { free(resolved) }
  return String(cString: resolved)
}

/// Asks the user whether to open a repository named by a link.
nonisolated struct TrustPrompt: Sendable {
  var confirm: @MainActor @Sendable (_ path: String) async -> Bool
}

nonisolated extension TrustPrompt: DependencyKey {
  static var liveValue: TrustPrompt {
    TrustPrompt(confirm: { path in TrustAlert.run(path: path) })
  }

  static var testValue: TrustPrompt {
    TrustPrompt(confirm: { _ in false })
  }
}

nonisolated extension DependencyValues {
  var trustPrompt: TrustPrompt {
    get { self[TrustPrompt.self] }
    set { self[TrustPrompt.self] = newValue }
  }
}

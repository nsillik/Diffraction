import Foundation

/// The coding agents Send to Agent can reach (see docs/agentic-features.md, "Live push").
///
/// The raw value is stored with each agent session Diffraction has heard from.
public enum AgentKind: String, Codable, Hashable, Sendable, CaseIterable {
  case claudeCode = "claude"
  case codex

  /// The agent's name, for the picker, the toolbar, and the footer.
  public var displayName: String {
    switch self {
    case .claudeCode: "Claude Code"
    case .codex: "Codex"
    }
  }

  /// The versions live push has been run against. Neither agent's push path is a public contract, so other
  /// versions get the prompt copied instead, unless the user allows untested versions.
  public var testedVersions: ClosedRange<AgentVersion> {
    switch self {
    case .claudeCode: AgentVersion([2, 1, 325])...AgentVersion([2, 1, 327])
    case .codex: AgentVersion([0, 174, 0])...AgentVersion([0, 174, 0])
    }
  }

  /// The tested range in words, such as "2.1.325 to 2.1.327", or "0.174.0" when it is one version.
  public var testedVersionsDescription: String {
    let range = testedVersions
    return range.lowerBound == range.upperBound
      ? range.lowerBound.description : "\(range.lowerBound) to \(range.upperBound)"
  }
}

/// An agent's version, such as Claude Code's 2.1.326 or Codex's 0.174.0.
public struct AgentVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
  public var components: [Int]

  public init(_ components: [Int]) {
    self.components = components
  }

  /// Parses `2.1.326`, `2.1.326 (Claude Code)`, or `codex-cli 0.174.0`: the first word that is a version. A
  /// prerelease or build suffix, as in `0.175.0-alpha.2` or `2.1.326+abc`, is ignored, so it compares as its
  /// release does.
  public init?(_ text: String) {
    for word in text.split(whereSeparator: \.isWhitespace) {
      let release = word.prefix { $0 != "-" && $0 != "+" }
      let parts = release.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
      guard parts.count >= 2, parts.count <= 4, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { continue }
      components = parts.map { $0! }
      return
    }
    return nil
  }

  public var description: String { components.map(String.init).joined(separator: ".") }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    let count = max(lhs.components.count, rhs.components.count)
    for index in 0..<count {
      let left = index < lhs.components.count ? lhs.components[index] : 0
      let right = index < rhs.components.count ? rhs.components[index] : 0
      if left != right { return left < right }
    }
    return false
  }
}

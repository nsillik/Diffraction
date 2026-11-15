import Foundation

/// What a window compares (see docs/base-features.md, "Comparisons").
public enum Comparison: Hashable, Sendable, Codable {
  /// The working tree against HEAD, including untracked files that are not ignored.
  case workingTree
  /// The index against HEAD.
  case staged
  /// A commit or range, in git's own revision syntax.
  case revision(String)
  /// A pull request by number.
  case pullRequest(Int)

  /// A short name for window titles.
  public var title: String {
    switch self {
    case .workingTree: "Working Tree"
    case .staged: "Staged Changes"
    case let .revision(revision): revision
    case let .pullRequest(number): "Pull Request #\(number)"
    }
  }
}

/// A repository located from a path.
public struct Repository: Hashable, Sendable {
  /// The top level of the working tree, as an absolute path.
  public var topLevel: String
  /// This worktree's git directory.
  public var gitDirectory: String
  /// The directory shared by all worktrees of the repository. Reviews are keyed by it.
  public var commonDirectory: String
  public var head: Head
  /// Whether git calls must pass `-c core.fsmonitor=false`. Only the built-in daemon (`true`) is honoured.
  public var disablesFSMonitor: Bool
  /// The user's `diff.renames` setting, which plumbing commands need passed explicitly.
  public var renameDetection: RenameDetection

  public init(
    topLevel: String,
    gitDirectory: String,
    commonDirectory: String,
    head: Head,
    disablesFSMonitor: Bool,
    renameDetection: RenameDetection = .renames
  ) {
    self.topLevel = topLevel
    self.gitDirectory = gitDirectory
    self.commonDirectory = commonDirectory
    self.head = head
    self.disablesFSMonitor = disablesFSMonitor
    self.renameDetection = renameDetection
  }

  /// The repository's folder name.
  public var name: String { (topLevel as NSString).lastPathComponent }

  public enum Head: Hashable, Sendable {
    /// On a branch. The commit is nil when the branch has no commits yet.
    case branch(String, commit: String?)
    /// A detached HEAD at a commit.
    case detached(commit: String)

    public var commit: String? {
      switch self {
      case let .branch(_, commit): commit
      case let .detached(commit): commit
      }
    }

    /// The branch name, or a short commit id when detached.
    public var displayName: String {
      switch self {
      case let .branch(name, _): name
      case let .detached(commit): "detached at \(commit.prefix(8))"
      }
    }
  }
}

/// How a diff detects renames and copies, from `diff.renames`.
public enum RenameDetection: Hashable, Sendable {
  case off
  case renames
  case copies

  /// Git's default, when `diff.renames` is unset, is to detect renames.
  public init(configValue: String?) {
    switch configValue?.lowercased() {
    case "false", "no", "off", "0": self = .off
    case "copies", "copy": self = .copies
    default: self = .renames
    }
  }

  public var flags: [String] {
    switch self {
    case .off: ["--no-renames"]
    case .renames: ["-M"]
    case .copies: ["-C"]
    }
  }
}

/// One changed path in a comparison.
public struct ChangedFile: Hashable, Sendable, Identifiable {
  public var path: String
  public var status: Status

  public init(path: String, status: Status) {
    self.path = path
    self.status = status
  }

  public var id: String { path }

  public enum Status: Hashable, Sendable {
    case added
    case modified
    case deleted
    case renamed(from: String, similarity: Int)
    case copied(from: String, similarity: Int)
    /// The file's type changed, for example from a regular file to a symlink.
    case typeChanged
    /// The path has unresolved merge conflicts.
    case unmerged
    /// Not tracked by git and not ignored. Shown as an added file, marked untracked.
    case untracked

    /// A one-letter code, as git prints it. Untracked files use `?`.
    public var code: String {
      switch self {
      case .added: "A"
      case .modified: "M"
      case .deleted: "D"
      case .renamed: "R"
      case .copied: "C"
      case .typeChanged: "T"
      case .unmerged: "U"
      case .untracked: "?"
      }
    }
  }
}

public enum GitError: Error, Equatable, Sendable, LocalizedError {
  case pathNotFound(String)
  case notARepository(String)
  case bareRepository(String)
  /// The path is inside a `.git` directory rather than a working tree.
  case insideGitDirectory(String)
  case commandFailed(arguments: [String], status: Int32, message: String)
  case unexpectedOutput(arguments: [String])
  case tool(ToolError)
  case launchFailed(String)
  /// The comparison is not built yet.
  case unsupportedComparison(Comparison)

  public var errorDescription: String? {
    switch self {
    case let .pathNotFound(path): "There is no folder at \(path)."
    case let .notARepository(path): "\(path) is not in a git repository."
    case let .bareRepository(path): "\(path) is a bare repository, which has no working tree to compare."
    case let .insideGitDirectory(path): "\(path) is inside a .git directory, not a working tree."
    case let .commandFailed(arguments, status, message):
      "git \(arguments.joined(separator: " ")) failed with status \(status)\(message.isEmpty ? "." : ": \(message)")"
    case let .unexpectedOutput(arguments): "git \(arguments.joined(separator: " ")) printed output Diffraction cannot read."
    case let .tool(error): error.errorDescription
    case let .launchFailed(message): message
    case let .unsupportedComparison(comparison): "This comparison is not supported yet: \(comparison.title)."
    }
  }
}

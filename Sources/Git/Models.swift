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
  /// The user's `diff.algorithm` setting, which plumbing commands also ignore. Nil means git's default.
  public var diffAlgorithm: String?
  /// The base a review pinned, for working-tree and staged comparisons: a commit, or the empty tree. They
  /// then compare against it instead of HEAD, so an agent's commit changes nothing on screen (see
  /// docs/agentic-features.md, "Review model"). Nil follows HEAD.
  public var pinnedBase: ObjectID?
  /// Object folders git reads before the repository's own objects, in order, for comparing a review's
  /// snapshots: a scratch folder for the snapshot of the code now, then the review's folder (see
  /// docs/agentic-features.md, "Snapshots"). Any object git wrote would land in the first, never in the
  /// repository. Empty reads only the repository.
  public var objectDirectories: [String] = []
  /// Whether documents leave out whitespace changes, as `git diff -w` does. The window's whitespace toggle
  /// sets it. Content and line maps are unaffected: only which lines count as changed.
  public var ignoresWhitespace = false
  /// Generated files and lockfiles the reader chose to see, by path. Every other one is collapsed to its
  /// counts (see ``GeneratedFiles``).
  public var shownGeneratedPaths: Set<String> = []
  /// Folders of Git LFS content read before the local LFS store: a review's copies of the images its rounds
  /// recorded, by oid (see ``LFSStore``). Nothing is ever written to the local store.
  public var lfsObjectDirectories: [String] = []

  public init(
    topLevel: String,
    gitDirectory: String,
    commonDirectory: String,
    head: Head,
    disablesFSMonitor: Bool,
    renameDetection: RenameDetection = .renames,
    diffAlgorithm: String? = nil
  ) {
    self.topLevel = topLevel
    self.gitDirectory = gitDirectory
    self.commonDirectory = commonDirectory
    self.head = head
    self.disablesFSMonitor = disablesFSMonitor
    self.renameDetection = renameDetection
    self.diffAlgorithm = diffAlgorithm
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
  /// A revision that does not name a commit.
  case unknownRevision(String)
  /// A file's content is missing from the object store, as in a partial clone. It is never fetched.
  case contentUnavailable(path: String)
  /// A file changed on disk after the document was built. The next refresh shows the new version.
  case contentChanged(path: String)
  /// Rebuilding a new side from its base and patch did not give the blob id git printed.
  case rebuildMismatch(path: String)
  /// A review's pinned base is no longer in the repository.
  case pinnedBaseMissing(ObjectID)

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
    case let .unknownRevision(revision): "\(revision) does not name a commit in this repository."
    case let .contentUnavailable(path): "The content of \(path) is not available locally."
    case let .contentChanged(path): "\(path) changed on disk. It updates on the next refresh."
    case let .rebuildMismatch(path): "Diffraction could not rebuild \(path) from git's patch."
    case let .pinnedBaseMissing(id):
      "This review's base commit \(id.short) is no longer in the repository, so its diff cannot be shown. Its comments are kept."
    }
  }
}

import Foundation
import Git

/// What the `diffraction` command was asked to do, from its arguments.
public enum LaunchCommand: Equatable, Sendable {
  /// Open the repository containing `path` in a comparison. `guessedRevision` is true when the revision was
  /// a single bare word taken as a revision because no file or folder has its name.
  case open(path: String, comparison: Comparison, guessedRevision: Bool = false)
  case help
  case version
}

public enum LaunchArgumentsError: Error, Equatable, Sendable, LocalizedError {
  case unknownOption(String)
  case missingRevision
  case missingPath
  case repeatedRevision
  case invalidRevision(String)
  case stagedWithRevision
  case tooManyArguments
  case reservedSubcommand(String)

  public var errorDescription: String? {
    switch self {
    case let .unknownOption(option): "Unknown option \(option)."
    case .missingRevision: "--rev needs a revision, such as --rev main..feature."
    case .missingPath: "-- needs a path after it, such as -- main."
    case .repeatedRevision: "--rev was given more than once."
    case let .invalidRevision(revision): "Not a revision: \(revision)"
    case .stagedWithRevision: "--staged compares the index with HEAD, so it cannot take a revision."
    case .tooManyArguments: "Expected at most a path and a revision."
    case let .reservedSubcommand(word):
      "`diffraction \(word)` is not available yet. To open a folder named \(word), use ./\(word)."
    }
  }
}

/// Parses the `diffraction` command's arguments: `[path] [revision]`, `--staged`, and `--rev`.
///
/// One bare word that names an existing file or folder is a path. Any other bare word is a revision, in
/// git's own syntax, opened in the current directory. `--rev` forces a revision, and `--` forces the next
/// word to be a path. Revisions are passed to the app as they are; the app resolves them.
public enum LaunchArguments {
  /// Subcommands planned in docs/agentic-features.md, and the hidden LFS filter mode. A bare first word
  /// with one of these names is never a path or a revision.
  public static let reservedSubcommands: Set<String> = [
    "review", "thread", "reply", "addressed", "comment", "mcp", "setup", LFSPointerFilter.subcommand,
  ]

  public static let usage = """
    Usage: diffraction [path] [revision]
           diffraction [path] --rev <revision>
           diffraction [path] --staged
           diffraction --version
           diffraction --help

    Opens the git repository containing path (default: the current directory) in Diffraction.
    Diffraction starts if it is not running.

    With no revision, it shows the working tree against HEAD, including untracked files.
    A revision uses git's own syntax:
      <commit>      that commit against its first parent, such as HEAD or a1b2c3d
      <a>..<b>      b against a, such as main..feature
      <a>...<b>     b against the merge base of a and b, such as main...feature
    --staged shows the index against HEAD.

    A single word that names an existing file or folder is a path; any other word is a revision.
    A revision is checked before Diffraction opens: one that names no commit is an error here.
    Use --rev to give a revision that has the same name as a file or folder, such as --rev main.
    Use -- to give a path that is not there yet or looks like a revision, such as -- main.

    Reviews, for agents and scripts (run diffraction review --help for details):
      diffraction review show [review-id] [--json]
      diffraction review list [--all] [--json]
      diffraction thread show <comment-id> [--json]
      diffraction comment [--review r2] [--file path [--line n [--end-line n] [--side old|new]]] <text>
      diffraction reply <comment-id> [--addressed] <text>
      diffraction addressed <comment-id>...
      diffraction mcp

    Setting up Claude Code (run diffraction setup claude --help for details):
      diffraction setup claude [--dry-run] [--yes]

    To open a folder with one of these names, write it as a path, such as ./review.
    """

  public static func parse(
    _ arguments: [String],
    isExistingPath: (String) -> Bool
  ) throws(LaunchArgumentsError) -> LaunchCommand {
    var staged = false
    var explicitRevision: String?
    var explicitPath: String?
    var words: [String] = []
    var remaining = arguments[...]

    while let argument = remaining.popFirst() {
      switch argument {
      case "-h", "--help":
        return .help
      case "-v", "--version":
        return .version
      case "--staged":
        staged = true
      case "--rev":
        guard let value = remaining.popFirst() else { throw .missingRevision }
        guard explicitRevision == nil else { throw .repeatedRevision }
        explicitRevision = try validated(value)
      case let option where option.hasPrefix("--rev="):
        guard explicitRevision == nil else { throw .repeatedRevision }
        explicitRevision = try validated(String(option.dropFirst("--rev=".count)))
      case "--":
        guard let value = remaining.popFirst() else { throw .missingPath }
        guard explicitPath == nil, words.isEmpty else { throw .tooManyArguments }
        explicitPath = value
      case let option where option.hasPrefix("-"):
        throw .unknownOption(option)
      case "help" where words.isEmpty && explicitPath == nil:
        return .help
      case let word where words.isEmpty && explicitPath == nil && reservedSubcommands.contains(word):
        throw .reservedSubcommand(word)
      default:
        words.append(argument)
      }
    }

    // Sort the bare words into a path and a revision.
    var path = explicitPath
    var revision = explicitRevision
    var guessed = false
    for word in words {
      if path == nil, revision == nil, explicitRevision == nil, words.count == 1, !isExistingPath(word) {
        revision = try validated(word)
        guessed = true
      } else if path == nil {
        path = word
      } else if revision == nil {
        revision = try validated(word)
      } else {
        throw .tooManyArguments
      }
    }

    if staged, revision != nil { throw .stagedWithRevision }
    let comparison: Comparison = staged ? .staged : revision.map { .revision($0) } ?? .workingTree
    return .open(path: path ?? ".", comparison: comparison, guessedRevision: guessed)
  }

  /// A revision as the URL scheme accepts it: not empty, not starting with `-`, with no control characters.
  static func validated(_ revision: String) throws(LaunchArgumentsError) -> String {
    guard DiffractionURL.isValidRevision(revision) else { throw .invalidRevision(revision) }
    return revision
  }
}

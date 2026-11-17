import Foundation

/// Runs git with pinned flags and a controlled environment (see docs/tech-stack.md, "Running git").
public struct Git: Sendable {
  /// The `git` executable.
  public var executable: String
  /// The `PATH` given to git, so it can find helpers such as `git-lfs`.
  public var pathVariable: String
  /// Extra environment variables, applied last. Tests use this to isolate git from the user's config.
  public var additionalEnvironment: [String: String]
  /// The CLI that serves ``LFSPointerFilter``. Working-tree commands fail rather than run the real LFS
  /// filter, which writes into `.git/lfs`, when this is nil and a file needs it.
  public var lfsPointerFilter: String?

  public init(
    executable: String,
    pathVariable: String,
    additionalEnvironment: [String: String] = [:],
    lfsPointerFilter: String? = LFSPointerFilter.defaultExecutable()
  ) {
    self.executable = executable
    self.pathVariable = pathVariable
    self.additionalEnvironment = additionalEnvironment
    self.lfsPointerFilter = lfsPointerFilter
  }

  /// A git that uses the resolved `git` tool, or an error that names it.
  public init(tools: ToolEnvironment) throws(GitError) {
    do {
      let git = try tools.require(.git)
      self.init(executable: git.path, pathVariable: tools.pathVariable)
    } catch {
      throw .tool(error)
    }
  }

  /// The values of `diff.algorithm` that are passed on. Anything else is ignored.
  static let diffAlgorithms: Set<String> = ["myers", "default", "minimal", "patience", "histogram"]

  /// Output-format flags for every diff command.
  public static let diffFlags = [
    "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative",
    "--src-prefix=a/", "--dst-prefix=b/", "--full-index",
  ]

  /// Inherited variables that would point git at another repository or inject config and commands.
  static let strippedEnvironment: Set<String> = [
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM",
    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_EXTERNAL_DIFF", "GIT_DIFF_OPTS", "GIT_PAGER", "PAGER",
    "GIT_QUARANTINE_PATH", "GIT_EDITOR",
  ]

  /// The environment for every git call.
  public var environment: [String: String] {
    var environment = ProcessInfo.processInfo.environment.filter { key, _ in
      !Git.strippedEnvironment.contains(key) && !key.hasPrefix("GIT_CONFIG_KEY_") && !key.hasPrefix("GIT_CONFIG_VALUE_")
    }
    environment["PATH"] = pathVariable
    // Without this, `git status` and `git diff` rewrite the index and can lock out the agent's `git add`.
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    // Content missing from a partial clone is shown as unavailable, never fetched.
    environment["GIT_NO_LAZY_FETCH"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_PAGER"] = "cat"
    environment["LC_ALL"] = "C"
    environment.merge(additionalEnvironment) { _, new in new }
    return environment
  }

  /// Runs git in `directory` and returns its output whatever the exit status.
  ///
  /// When `disablesFSMonitor` is true, `-c core.fsmonitor=false` stops a repository's config from naming
  /// a command for git to run.
  public func run(
    _ arguments: [String],
    in directory: String,
    disablesFSMonitor: Bool = true,
    stopWhen: (@Sendable (_ newOutput: Data) -> Bool)? = nil
  ) async throws(GitError) -> SubprocessOutput {
    var fullArguments = ["-C", directory, "--no-pager"]
    if disablesFSMonitor { fullArguments += ["-c", "core.fsmonitor=false"] }
    fullArguments += arguments
    do {
      return try await Subprocess.run(
        executable: executable, arguments: fullArguments, environment: environment, stopWhen: stopWhen)
    } catch let SubprocessError.launchFailed(executable, code) {
      throw .launchFailed("git could not be started from \(executable): \(String(cString: strerror(code)))")
    } catch {
      throw .launchFailed("git could not be started: \(error)")
    }
  }

  /// Runs git and returns stdout, throwing if git exits with a non-zero status.
  public func output(_ arguments: [String], in directory: String, disablesFSMonitor: Bool = true) async throws(GitError)
    -> Data
  {
    let result = try await run(arguments, in: directory, disablesFSMonitor: disablesFSMonitor)
    guard result.status == 0 else {
      throw .commandFailed(arguments: arguments, status: result.status, message: result.standardErrorText)
    }
    return result.standardOutput
  }

  /// Runs git in a repository's top level, without the fsmonitor daemon.
  ///
  /// Listing changes and loading documents never use the daemon, because each query creates and deletes a
  /// cookie file under `.git` (see docs/tech-stack.md, "Running git").
  public func output(_ arguments: [String], in repository: Repository) async throws(GitError) -> Data {
    try await reading(repository).output(arguments, in: repository.topLevel, disablesFSMonitor: true)
  }

  /// This git, set to read a repository's ``Repository/objectDirectories`` first, with the repository's own
  /// objects as the last alternate, if it names any.
  func reading(_ repository: Repository) -> Git {
    reading(repository, from: repository.objectDirectories)
  }

  /// This git, reading `folders` in order and then the repository's own objects. The first folder is where
  /// git would write, so the repository's objects are only ever read.
  func reading(_ repository: Repository, from folders: [String]) -> Git {
    guard let first = folders.first else { return self }
    var git = self
    git.additionalEnvironment["GIT_OBJECT_DIRECTORY"] = first
    git.additionalEnvironment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] =
      (folders.dropFirst() + [(repository.commonDirectory as NSString).appendingPathComponent("objects")])
      .map(Self.alternateEntry)
      .joined(separator: ":")
    return git
  }

  /// One entry of `GIT_ALTERNATE_OBJECT_DIRECTORIES`, which separates entries with colons. A path with a
  /// colon, or one that starts with a double quote, is written as git reads a quoted entry: in double quotes,
  /// with backslashes, quotes, and control characters C-escaped (issue #27).
  static func alternateEntry(_ path: String) -> String {
    guard path.contains(":") || path.hasPrefix("\"") || path.contains(where: { $0.isNewline }) else { return path }
    var quoted = "\""
    for scalar in path.unicodeScalars {
      switch scalar {
      case "\\": quoted += "\\\\"
      case "\"": quoted += "\\\""
      case "\n": quoted += "\\n"
      case "\t": quoted += "\\t"
      case "\r": quoted += "\\r"
      default: quoted.unicodeScalars.append(scalar)
      }
    }
    return quoted + "\""
  }
}

// MARK: - Locating a repository

extension Git {
  /// Finds the repository that contains `path`: its top level, git directories, and HEAD.
  public func locateRepository(at path: String) async throws(GitError) -> Repository {
    let directory = try Git.existingDirectory(path)

    let kind = try await run(
      ["rev-parse", "--is-bare-repository", "--is-inside-git-dir"], in: directory)
    guard kind.status == 0 else {
      if kind.standardErrorText.contains("not a git repository") { throw .notARepository(directory) }
      throw .commandFailed(arguments: ["rev-parse"], status: kind.status, message: kind.standardErrorText)
    }
    let flags = Git.lines(kind.standardOutput)
    if flags.first == "true" { throw .bareRepository(directory) }
    if flags.dropFirst().first == "true" { throw .insideGitDirectory(directory) }

    let pathArguments = [
      "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir",
    ]
    let paths = Git.lines(try await output(pathArguments, in: directory))
    guard paths.count == 3 else { throw .unexpectedOutput(arguments: pathArguments) }
    let topLevel = paths[0]

    async let branchResult = run(["symbolic-ref", "-q", "HEAD"], in: topLevel)
    async let commitResult = run(["rev-parse", "-q", "--verify", "HEAD^{commit}"], in: topLevel)
    // Read the repository's own value, so no `-c` override here. Reading config runs nothing.
    async let fsmonitorResult = run(
      ["config", "--type=bool", "--get", "core.fsmonitor"], in: topLevel, disablesFSMonitor: false)
    // Plumbing ignores `diff.renames`, so it is read and passed on explicitly.
    async let renamesResult = run(["config", "--get", "diff.renames"], in: topLevel)
    async let algorithmResult = run(["config", "--get", "diff.algorithm"], in: topLevel)

    let branch: SubprocessOutput
    let commit: SubprocessOutput
    let fsmonitor: SubprocessOutput
    let renames: SubprocessOutput
    let algorithm: SubprocessOutput
    do {
      (branch, commit, fsmonitor, renames, algorithm) = try await (
        branchResult, commitResult, fsmonitorResult, renamesResult, algorithmResult
      )
    } catch {
      throw Git.typed(error)
    }

    let commitID = commit.status == 0 ? Git.lines(commit.standardOutput).first : nil
    let head: Repository.Head
    if branch.status == 0, let reference = Git.lines(branch.standardOutput).first {
      let name = reference.hasPrefix("refs/heads/") ? String(reference.dropFirst("refs/heads/".count)) : reference
      head = .branch(name, commit: commitID)
    } else if let commitID {
      head = .detached(commit: commitID)
    } else {
      throw .unexpectedOutput(arguments: ["symbolic-ref", "-q", "HEAD"])
    }

    // Only the built-in daemon (`true`) is honoured. A command path fails `--type=bool` and is overridden.
    let honoursFSMonitor = fsmonitor.status == 0 && Git.lines(fsmonitor.standardOutput).first == "true"

    return Repository(
      topLevel: topLevel,
      gitDirectory: paths[1],
      commonDirectory: paths[2],
      head: head,
      disablesFSMonitor: !honoursFSMonitor,
      renameDetection: RenameDetection(configValue: renames.status == 0 ? Git.lines(renames.standardOutput).first : nil),
      diffAlgorithm: algorithm.status == 0
        ? Git.lines(algorithm.standardOutput).first.flatMap { Git.diffAlgorithms.contains($0.lowercased()) ? $0.lowercased() : nil }
        : nil
    )
  }

  /// Resolves `path` to an absolute directory with symlinks resolved. A file resolves to its parent.
  static func existingDirectory(_ path: String) throws(GitError) -> String {
    let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
    guard let resolved = realpath(absolute, nil) else { throw .pathNotFound(absolute) }
    defer { free(resolved) }
    let canonical = String(cString: resolved)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory) else {
      throw .pathNotFound(absolute)
    }
    return isDirectory.boolValue ? canonical : (canonical as NSString).deletingLastPathComponent
  }
}

// MARK: - Changed files

extension Git {
  /// Lists the changed files in a comparison. Only the working tree comparison exists in milestone 0.
  public func changedFiles(in repository: Repository, comparison: Comparison) async throws(GitError) -> [ChangedFile] {
    switch comparison {
    case .workingTree:
      return try await workingTreeChanges(in: repository)
    case .staged, .revision, .pullRequest:
      throw .unsupportedComparison(comparison)
    }
  }

  /// Tracked changes against HEAD, plus untracked files that are not ignored.
  ///
  /// Porcelain `git diff` takes the index lock and rewrites the index when files are stat-dirty, even
  /// with `GIT_OPTIONAL_LOCKS=0` (git 2.54), which can make an agent's `git add` fail. Plumbing
  /// `diff-index` never writes the index, but reports a stat-dirty file as modified with a null object id.
  /// Those files are hashed with `hash-object`, which also writes nothing, and dropped if unchanged.
  func workingTreeChanges(in repository: Repository) async throws(GitError) -> [ChangedFile] {
    // HEAD, or the empty tree when there are no commits yet.
    let base = try await resolve(.workingTree, in: repository).base.id.rawValue
    let lfs = await lfsHandling(in: repository)
    let diffArguments =
      workingTreeConfiguration(lfs) + ["diff-index", "--raw", "-z", "--no-abbrev"] + repository.renameDetection.flags
      + Git.diffFlags + [base, "--"]
    async let tracked = output(diffArguments, in: repository)
    async let untracked = output(["ls-files", "-z", "--others", "--exclude-standard"], in: repository)

    let trackedOutput: Data
    let untrackedOutput: Data
    do {
      (trackedOutput, untrackedOutput) = try await (tracked, untracked)
    } catch {
      throw Git.typed(error)
    }
    let entries = try Git.parseRaw(trackedOutput, arguments: diffArguments)
    let unchanged = await statDirtyButUnchanged(entries, in: repository, lfs: lfs)
    var files = entries.filter { !unchanged.contains($0.file.path) }.map(\.file)
    files += Git.nullSeparated(untrackedOutput).map { ChangedFile(path: $0, status: .untracked) }
    return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
  }

  /// Paths that `diff-index` reported only because their stat information changed. A file that cannot be
  /// hashed, such as an LFS file without the pointer filter, counts as changed.
  func statDirtyButUnchanged(_ entries: [RawEntry], in repository: Repository, lfs: LFSHandling) async -> Set<String> {
    let candidates = entries.filter { entry in
      entry.file.status == .modified && entry.destinationIsWorkingTree
        && entry.sourceMode == entry.destinationMode && RawEntry.regularFileModes.contains(entry.sourceMode)
    }
    var unchanged: Set<String> = []
    // Paths go on the command line, in chunks well under the argument limit.
    for start in stride(from: 0, to: candidates.count, by: 500) {
      let chunk = candidates[start..<min(start + 500, candidates.count)]
      // Filters apply, so the hash matches the index. The LFS filter is the pointer-only one.
      let arguments = workingTreeConfiguration(lfs) + ["hash-object", "--"] + chunk.map(\.file.path)
      guard let output = try? await output(arguments, in: repository) else { continue }
      let ids = Git.lines(output)
      guard ids.count == chunk.count else { continue }
      for (entry, id) in zip(chunk, ids) where id == entry.sourceID {
        unchanged.insert(entry.file.path)
      }
    }
    return unchanged
  }

  /// One record of `git diff-index --raw -z` output.
  struct RawEntry: Equatable {
    static let regularFileModes: Set<String> = ["100644", "100755"]

    var sourceMode: String
    var destinationMode: String
    var sourceID: String
    var destinationID: String
    var file: ChangedFile

    /// A null destination id means git did not hash the working-tree file, because its stat changed.
    var destinationIsWorkingTree: Bool { destinationID.allSatisfy { $0 == "0" } }
  }

  /// Parses `git diff-index --raw -z --no-abbrev` output.
  static func parseRaw(_ data: Data, arguments: [String] = []) throws(GitError) -> [RawEntry] {
    var fields = nullSeparated(data)[...]
    var entries: [RawEntry] = []
    while let header = fields.popFirst() {
      let parts = header.split(separator: " ").map(String.init)
      guard header.hasPrefix(":"), parts.count == 5, let letter = parts[4].first else {
        throw .unexpectedOutput(arguments: arguments)
      }
      let score = Int(parts[4].dropFirst()) ?? 0
      guard let first = fields.popFirst() else { throw .unexpectedOutput(arguments: arguments) }
      let file: ChangedFile
      switch letter {
      case "R", "C":
        guard let destination = fields.popFirst() else { throw .unexpectedOutput(arguments: arguments) }
        file = ChangedFile(
          path: destination,
          status: letter == "R" ? .renamed(from: first, similarity: score) : .copied(from: first, similarity: score))
      case "A": file = ChangedFile(path: first, status: .added)
      case "D": file = ChangedFile(path: first, status: .deleted)
      case "T": file = ChangedFile(path: first, status: .typeChanged)
      case "U": file = ChangedFile(path: first, status: .unmerged)
      default: file = ChangedFile(path: first, status: .modified)
      }
      entries.append(
        RawEntry(
          sourceMode: String(parts[0].dropFirst()), destinationMode: parts[1], sourceID: parts[2],
          destinationID: parts[3], file: file))
    }
    return entries
  }

  /// Restores the error type that `async let` erases.
  static func typed(_ error: any Error) -> GitError {
    error as? GitError ?? .launchFailed("\(error)")
  }

  /// Splits NUL-terminated fields.
  static func nullSeparated(_ data: Data) -> [String] {
    data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Splits newline-terminated output into lines.
  static func lines(_ data: Data) -> [String] {
    String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
      .filter { !$0.isEmpty }
  }
}

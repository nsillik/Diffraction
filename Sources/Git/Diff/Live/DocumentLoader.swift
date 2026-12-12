import Darwin
import Foundation

/// How long each stage of a document load took, for performance reports.
public struct DocumentLoadTimings: Sendable, CustomStringConvertible {
  /// Resolving the comparison's revisions.
  public var resolve: Duration = .zero
  /// The patch, the raw listing, and the untracked listing, which run at the same time.
  public var git: Duration = .zero
  public var parse: Duration = .zero
  /// Reading base blobs for line counts, and reading untracked files.
  public var contents: Duration = .zero
  public var build: Duration = .zero
  public var total: Duration = .zero
  public var patchBytes = 0

  public var description: String {
    func ms(_ duration: Duration) -> String {
      String(format: "%.1f", Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1e3)
    }
    return "total \(ms(total)) ms: resolve \(ms(resolve)), git \(ms(git)), parse \(ms(parse)), "
      + "contents \(ms(contents)), build \(ms(build)); patch \(patchBytes) bytes"
  }
}

// MARK: - Resolving comparisons

extension Git {
  /// Pins a comparison's sides (see docs/diff-model.md, "Types").
  public func resolve(_ comparison: Comparison, in repository: Repository) async throws(GitError) -> ResolvedComparison {
    switch comparison {
    case .workingTree, .staged:
      if let pin = repository.pinnedBase {
        return ResolvedComparison(
          comparison: comparison, base: try await pinnedBase(pin, in: repository),
          head: comparison == .staged ? .index : .workingTree)
      }
      // HEAD is resolved on every load, because `repository` is a snapshot and HEAD moves.
      let head = try await run(["rev-parse", "--verify", "-q", "HEAD^{commit}"], in: repository)
      let base: ResolvedComparison.Base
      if head.status == 0, let id = Git.objectID(head.standardOutput) {
        base = .commit(id)
      } else {
        base = .emptyTree(try await emptyTree(in: repository))
      }
      return ResolvedComparison(comparison: comparison, base: base, head: comparison == .staged ? .index : .workingTree)

    case let .revision(revision):
      switch RevisionForm(revision) {
      case let .mergeBase(left, right):
        async let leftResult = commit(left, in: repository)
        async let rightResult = commit(right, in: repository)
        let leftCommit: ObjectID
        let rightCommit: ObjectID
        do {
          (leftCommit, rightCommit) = try await (leftResult, rightResult)
        } catch {
          throw Git.typed(error)
        }
        let mergeBase = try await run(["merge-base", leftCommit.rawValue, rightCommit.rawValue], in: repository)
        guard mergeBase.status == 0, let id = Git.objectID(mergeBase.standardOutput) else {
          throw .unknownRevision(revision)
        }
        return ResolvedComparison(
          comparison: comparison, base: .mergeBase(id, of: left, right), head: .commit(rightCommit))
      case let .range(left, right):
        async let leftResult = commit(left, in: repository)
        async let rightResult = commit(right, in: repository)
        let leftCommit: ObjectID
        let rightCommit: ObjectID
        do {
          (leftCommit, rightCommit) = try await (leftResult, rightResult)
        } catch {
          throw Git.typed(error)
        }
        return ResolvedComparison(comparison: comparison, base: .commit(leftCommit), head: .commit(rightCommit))
      case .commit:
        break
      }
      let head = try await commit(revision, in: repository)
      let parent = try await run(
        ["rev-parse", "--verify", "-q", "--end-of-options", head.rawValue + "^1"], in: repository)
      let base: ResolvedComparison.Base
      if parent.status == 0, let id = Git.objectID(parent.standardOutput) {
        base = .commit(id)
      } else {
        base = .emptyTree(try await emptyTree(in: repository))
      }
      return ResolvedComparison(comparison: comparison, base: base, head: .commit(head))

    case .pullRequest:
      throw .unsupportedComparison(comparison)
    }
  }

  /// A review's pinned base, checked to still be there: a commit, or the empty tree for a review started on
  /// an unborn HEAD. A base that is gone, such as after history was rewritten and pruned, is an error that
  /// says so, never a different diff.
  func pinnedBase(_ pin: ObjectID, in repository: Repository) async throws(GitError) -> ResolvedComparison.Base {
    let commit = try await run(["rev-parse", "--verify", "-q", "--end-of-options", pin.rawValue + "^{commit}"], in: repository)
    if commit.status == 0, let id = Git.objectID(commit.standardOutput) { return .commit(id) }
    let empty = try await emptyTree(in: repository)
    if pin == empty { return .emptyTree(empty) }
    throw .pinnedBaseMissing(pin)
  }

  /// The sides of a revision that name no commit, or none. One `rev-parse` per side, which writes nothing.
  /// The CLI checks this before it hands a revision to the app.
  public func unresolvedSides(of revision: String, in repository: Repository) async throws(GitError) -> [String] {
    var unresolved: [String] = []
    for side in RevisionForm(revision).sides {
      do {
        _ = try await commit(side, in: repository)
      } catch .unknownRevision {
        unresolved.append(side)
      }
    }
    return unresolved
  }

  func commit(_ revision: String, in repository: Repository) async throws(GitError) -> ObjectID {
    guard Git.isSafeRevision(revision) else { throw .unknownRevision(revision) }
    let result = try await run(
      ["rev-parse", "--verify", "-q", "--end-of-options", revision + "^{commit}"], in: repository)
    guard result.status == 0, let id = Git.objectID(result.standardOutput) else { throw .unknownRevision(revision) }
    return id
  }

  /// The first line of output as an object id, if it is one.
  static func objectID(_ output: Data) -> ObjectID? {
    Git.lines(output).first.flatMap(ObjectID.init(validating:))
  }

  static func isSafeRevision(_ revision: String) -> Bool {
    !revision.isEmpty && !revision.hasPrefix("-")
      && !revision.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }

  /// The empty tree in the repository's hash format. `hash-object` without `-w` writes nothing.
  func emptyTree(in repository: Repository) async throws(GitError) -> ObjectID {
    let arguments = ["hash-object", "-t", "tree", "/dev/null"]
    guard let id = Git.objectID(try await output(arguments, in: repository)) else {
      throw .unexpectedOutput(arguments: arguments)
    }
    return id
  }

  /// Runs git in a repository's top level without the fsmonitor daemon, like ``output(_:in:)-(_,Repository)``.
  func run(
    _ arguments: [String],
    in repository: Repository,
    stopWhen: (@Sendable (_ newOutput: Data) -> Bool)? = nil
  ) async throws(GitError) -> SubprocessOutput {
    try await reading(repository).run(arguments, in: repository.topLevel, disablesFSMonitor: true, stopWhen: stopWhen)
  }

  /// How working-tree commands treat Git LFS.
  enum LFSHandling: Equatable {
    /// No LFS filter is configured, so nothing is overridden.
    case notConfigured
    /// The configured filter is replaced with the pointer-only filter.
    case pointerFilter
    /// No pointer filter is available. LFS files are left out and shown as unavailable.
    case unavailable
  }

  func lfsHandling(in repository: Repository) async -> LFSHandling {
    let configured = try? await run(["config", "--get-regexp", "^filter\\.lfs\\.(process|clean)$"], in: repository)
    guard configured?.status == 0 else { return .notConfigured }
    return lfsPointerFilter == nil ? .unavailable : .pointerFilter
  }

  /// `-c` arguments for commands that read working-tree files, which run `.gitattributes` filters.
  ///
  /// The LFS filter is replaced with the pointer-only filter. Without one, it is replaced with a filter that
  /// fails, so a file the loader did not leave out makes git fail rather than write into `.git/lfs`.
  func workingTreeConfiguration(_ lfs: LFSHandling) -> [String] {
    switch lfs {
    case .notConfigured: []
    case .pointerFilter: LFSPointerFilter.gitConfiguration(executable: lfsPointerFilter ?? "")
    case .unavailable: ["-c", "filter.lfs.process=false", "-c", "filter.lfs.required=true"]
    }
  }

  /// The paths whose `filter` attribute is `lfs`.
  func lfsFiltered(_ paths: [String], in repository: Repository) async -> Set<String> {
    var result = Set<String>()
    for start in stride(from: 0, to: paths.count, by: 200) {
      let chunk = Array(paths[start..<min(start + 200, paths.count)])
      guard let output = try? await run(["check-attr", "-z", "filter", "--"] + chunk, in: repository), output.status == 0
      else { continue }
      // Triples of path, attribute, value.
      let fields = Git.nullSeparated(output.standardOutput)
      for index in stride(from: 0, to: fields.count - 2, by: 3) where fields[index + 2] == "lfs" {
        result.insert(fields[index])
      }
    }
    return result
  }
}

// MARK: - Loading documents

extension Git {
  /// Builds the document for a comparison. Runs only read-only git commands.
  ///
  /// A window passes the document it showed before as `following`, so the new one continues its
  /// generation and row ids (see docs/diff-model.md, "Identity").
  public func loadDocument(
    _ comparison: Comparison,
    in repository: Repository,
    following previous: DiffDocument? = nil,
    cache: ContentCache = ContentCache()
  ) async throws(GitError) -> DiffDocument {
    try await loadDocumentWithTimings(comparison, in: repository, following: previous, cache: cache).document
  }

  public func loadDocumentWithTimings(
    _ comparison: Comparison,
    in repository: Repository,
    following previous: DiffDocument? = nil,
    cache: ContentCache = ContentCache()
  ) async throws(GitError) -> (document: DiffDocument, timings: DocumentLoadTimings) {
    let start = ContinuousClock.now
    let resolved = try await resolve(comparison, in: repository)
    return try await loadResolvedDocument(resolved, in: repository, following: previous, cache: cache, start: start)
  }

  /// Builds the document for a comparison already resolved, such as two of a review's snapshots, which are
  /// trees rather than commits. Runs only read-only git commands.
  public func loadDocument(
    resolved: ResolvedComparison,
    in repository: Repository,
    following previous: DiffDocument? = nil,
    cache: ContentCache = ContentCache()
  ) async throws(GitError) -> DiffDocument {
    try await loadResolvedDocument(resolved, in: repository, following: previous, cache: cache, start: .now).document
  }

  func loadResolvedDocument(
    _ resolved: ResolvedComparison,
    in repository: Repository,
    following previous: DiffDocument?,
    cache: ContentCache,
    start: ContinuousClock.Instant
  ) async throws(GitError) -> (document: DiffDocument, timings: DocumentLoadTimings) {
    let clock = ContinuousClock()
    var timings = DocumentLoadTimings()
    let isWorkingTree = resolved.head == .workingTree
    let lfs: LFSHandling = isWorkingTree ? await lfsHandling(in: repository) : .notConfigured
    timings.resolve = start.duration(to: clock.now)

    // Plumbing only: porcelain `git diff` can rewrite the index (see docs/tech-stack.md, "Running git").
    let configuration = workingTreeConfiguration(lfs)
    var command: [String]
    var trees = [resolved.base.id.rawValue]
    switch resolved.head {
    case .workingTree:
      command = ["diff-index"]
    case .index:
      command = ["diff-index", "--cached"]
    case let .commit(id):
      command = ["diff-tree", "-r"]
      trees.append(id.rawValue)
    }
    var options = repository.renameDetection.flags + Git.diffFlags
    if let algorithm = repository.diffAlgorithm { options.append("--diff-algorithm=\(algorithm)") }
    let rawArguments = configuration + command + ["--raw", "-z", "--no-abbrev"] + options + trees + ["--"]

    // The raw listing first: it names unmerged paths safely, and gives the sizes to check before diffing.
    let gitStart = clock.now
    async let rawOutput = output(rawArguments, in: repository)
    async let untrackedOutput = isWorkingTree ? untrackedPaths(in: repository) : UntrackedPaths()
    let rawData: Data
    var untracked: UntrackedPaths
    do {
      (rawData, untracked) = try await (rawOutput, untrackedOutput)
    } catch {
      throw Git.typed(error)
    }
    let rawEntries = try Git.parseRaw(rawData, arguments: rawArguments)
    // While the index still names a deleted file, Git can omit its replacement folder (issue #24).
    // After git rm the normal listing already covers it, possibly as a collapsed directory.
    if isWorkingTree {
      let replaced = rawEntries.filter { $0.destinationMode == "000000" && Git.isDirectory(repository.topLevel + "/" + $0.file.path) }
      let folders = Set(replaced.map { $0.file.path })
      for index in untracked.directories.indices where folders.contains(untracked.directories[index].path) {
        // Keep the directory distinct from the deleted file, just as the fallback listing does.
        untracked.directories[index].path += "/"
      }
      for entry in replaced {
        let folder = entry.file.path
        let prefix = folder + "/"
        guard !untracked.files.contains(where: { $0.hasPrefix(prefix) }),
          !untracked.directories.contains(where: { $0.path.hasPrefix(prefix) || folder.hasPrefix($0.path + "/") })
        else { continue }
        do {
          let under = try await untrackedFiles(under: folder, in: repository)
          untracked.files += under.files
          untracked.directories += under.directories
        } catch {
          throw Git.typed(error)
        }
      }
    }
    for entry in rawEntries {
      guard ObjectID(validating: entry.sourceID) != nil, ObjectID(validating: entry.destinationID) != nil else {
        throw .unexpectedOutput(arguments: rawArguments)
      }
    }
    let raw = Dictionary(rawEntries.map { ($0.file.path, $0) }, uniquingKeysWith: { first, _ in first })

    let catFile = try CatFile(git: reading(repository), directory: repository.topLevel, disablesFSMonitor: true)
    var entries: [PendingFile] = []
    var patches: [FilePatch] = []
    do {
      var notices: [PendingFile] = []
      var excluded: [String] = []
      let changed = rawEntries.filter { $0.file.status != .unmerged }
      for entry in rawEntries where entry.file.status == .unmerged {
        notices.append(rawFile(entry, content: .unmerged))
      }

      // Sizes, so too-large files never reach `-p`.
      let sizes = try await catFile.sizes(
        of: Array(Set(changed.flatMap { [$0.sourceID, $0.destinationID] }.compactMap(ObjectID.init(validating:)).filter { !$0.isNull })))
      var tooLarge: [(entry: RawEntry, size: Int)] = []
      for entry in changed {
        guard !(FileMode(octal: entry.sourceMode)?.isSubmodule ?? false),
          !(FileMode(octal: entry.destinationMode)?.isSubmodule ?? false)
        else { continue }
        let oldSize = ObjectID(validating: entry.sourceID).flatMap { sizes[$0] ?? nil } ?? 0
        var newSize = ObjectID(validating: entry.destinationID).flatMap { $0.isNull ? nil : sizes[$0] ?? nil } ?? 0
        if isWorkingTree, entry.destinationIsWorkingTree, entry.destinationMode != "000000" {
          newSize = Git.fileSize(repository.topLevel + "/" + entry.file.path) ?? 0
        }
        if max(oldSize, newSize) > DiffLimits.fileBytes { tooLarge.append((entry, max(oldSize, newSize))) }
      }
      if !tooLarge.isEmpty {
        // An LFS file is diffed as its small pointer, whatever its size on disk.
        let lfsPaths = lfs == .notConfigured ? [] : await lfsFiltered(tooLarge.map(\.entry.file.path), in: repository)
        tooLarge.removeAll { lfsPaths.contains($0.entry.file.path) }
        let unchanged = await statDirtyButUnchanged(
          tooLarge.map(\.entry).filter { $0.destinationIsWorkingTree }, in: repository, lfs: lfs)
        for (entry, size) in tooLarge where !unchanged.contains(entry.file.path) {
          notices.append(rawFile(entry, content: .tooLarge(byteCount: size)))
          excluded += Git.paths(of: entry)
        }
      }
      if lfs == .unavailable {
        // Without the pointer filter, LFS files cannot be read without writing to `.git/lfs`.
        let lfsPaths = await lfsFiltered(changed.map(\.file.path), in: repository)
        for entry in changed where lfsPaths.contains(entry.file.path) && !excluded.contains(entry.file.path) {
          notices.append(rawFile(entry, content: .unavailable))
          excluded += Git.paths(of: entry)
        }
      }

      // `--diff-filter=u` leaves out git's unquoted "* Unmerged path" lines; those files are notices above.
      func patchArguments(excluding paths: [String]) -> [String] {
        configuration + command + ["-p", "--diff-filter=u"] + options + trees + ["--"]
          + paths.map { ":(top,literal,exclude)\($0)" }
      }
      var patchData: Data
      do {
        patchData = try await output(patchArguments(excluding: excluded), in: repository)
      } catch {
        // A failing LFS filter fails the whole command. Leave LFS files out and show them as notices.
        guard lfs == .pointerFilter else { throw error }
        let lfsPaths = await lfsFiltered(changed.map(\.file.path), in: repository)
        guard !lfsPaths.isEmpty else { throw error }
        for entry in changed where lfsPaths.contains(entry.file.path) && !excluded.contains(entry.file.path) {
          notices.append(rawFile(entry, content: .unavailable))
          excluded += Git.paths(of: entry)
        }
        patchData = try await output(patchArguments(excluding: excluded), in: repository)
      }
      timings.git = gitStart.duration(to: clock.now)
      timings.patchBytes = patchData.count

      let parseStart = clock.now
      patches = PatchParser.mergeTypeChanges(try PatchParser.parse(patchData))
      patchData = Data()
      // Without whitespace changes, the hunks come from the same patch, so they describe the same version
      // of each file as its line counts and rebuilt new side (see ``IgnoringWhitespace``).
      var whitespaceHunks: [String: [DiffDocumentBuilder.PatchHunk]] = [:]
      if repository.ignoresWhitespace {
        for patch in patches { whitespaceHunks[patch.path] = IgnoringWhitespace.hunks(of: patch) }
      }
      timings.parse = parseStart.duration(to: clock.now)

      let contentsStart = clock.now
      var files = patches.map { pendingFile($0, raw: raw[$0.path]) }
      try await classifyLFSPointers(&files, in: repository)
      entries = try await measureAndCount(files, sizes: sizes, catFile: catFile, cache: cache) + notices
      if repository.ignoresWhitespace {
        for index in entries.indices where entries[index].hunks != nil {
          entries[index].hunks = whitespaceHunks[entries[index].path] ?? entries[index].hunks
        }
      }
      timings.contents = contentsStart.duration(to: clock.now)
    } catch {
      await catFile.close()
      throw Git.typed(error)
    }
    await catFile.close()

    let untrackedStart = clock.now
    for directory in untracked.directories {
      entries.append(
        PendingFile(
          path: directory.path, status: .untracked, old: nil,
          new: FileSide(path: directory.path, mode: .directory, blob: nil),
          content: .untrackedDirectory(fileCount: directory.fileCount, byteCount: directory.byteCount)))
    }
    entries += await untrackedFiles(untracked.files, in: repository, like: resolved.base.id, cache: cache)
    timings.contents += untrackedStart.duration(to: clock.now)

    // Generated files and lockfiles collapse to their counts, unless the reader asked to see them.
    let candidates = entries.filter { $0.hunks != nil && !repository.shownGeneratedPaths.contains($0.path) }.map(\.path)
    if !candidates.isEmpty {
      // A commit's own attributes decide for a comparison that ends at a commit.
      let source: ObjectID? = if case let .commit(head) = resolved.head { head } else { nil }
      let generated = await generatedPaths(candidates, in: repository, source: source)
      for index in entries.indices where generated.contains(entries[index].path) {
        guard let hunks = entries[index].hunks else { continue }
        let lines = hunks.flatMap(\.lines)
        entries[index].content = .generated(
          added: lines.count { $0 == .added }, removed: lines.count { $0 == .removed })
        entries[index].hunks = nil
      }
    }

    let buildStart = clock.now
    entries.sort { PathOrder.areInIncreasingOrder($0.path, $1.path) }
    var builder = DiffDocumentBuilder(
      comparison: resolved, generation: previous.map { $0.generation + 1 } ?? 0,
      firstRowID: previous?.nextRowID ?? RowID(0))
    builder.reserveCapacity(lines: patches.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }, files: entries.count)
    for entry in entries {
      if let hunks = entry.hunks {
        builder.appendTextFile(status: entry.status, old: entry.old, new: entry.new, hunks: hunks, patch: entry.patch)
      } else {
        builder.appendFile(status: entry.status, old: entry.old, new: entry.new, content: entry.content)
      }
    }
    var document = builder.build()
    document.ignoresWhitespace = repository.ignoresWhitespace
    timings.build = buildStart.duration(to: clock.now)
    timings.total = start.duration(to: clock.now)
    return (document, timings)
  }

  /// Files whose patch is an LFS pointer on each side become LFS files, shown by their content rather than
  /// as the pointers' text (issue #71). A file must be marked `filter=lfs`, and each side's pointer must hash
  /// to the blob git listed. A file the reader asked to see as text, as with generated files, stays text.
  private func classifyLFSPointers(
    _ files: inout [(file: PendingFile, patch: FilePatch)], in repository: Repository
  ) async throws(GitError) {
    var pointers: [Int: (old: LFSPointer?, new: LFSPointer?)] = [:]
    for (index, entry) in files.enumerated() where entry.file.hunks != nil && !entry.patch.typeChanged {
      guard !repository.shownGeneratedPaths.contains(entry.file.path),
        let sides = LFSPointer.sides(
          ofPatch: entry.patch.hunkBytes, oldBlob: entry.file.old?.blob, newBlob: entry.file.new?.blob)
      else { continue }
      pointers[index] = sides
    }
    guard !pointers.isEmpty else { return }
    let filtered = await lfsFiltered(pointers.keys.map { files[$0].file.path }, in: repository)
    for (index, sides) in pointers where filtered.contains(files[index].file.path) {
      files[index].file.hunks = nil
      files[index].file.content = .lfs(old: sides.old, new: sides.new)
    }
  }

  /// A file ready for the builder: text with hunks, or another kind of content.
  struct PendingFile {
    var path: String
    var status: ChangedFile.Status
    var old: FileSide?
    var new: FileSide?
    var content: DiffFile.Content = .binary
    var hunks: [DiffDocumentBuilder.PatchHunk]? = nil
    var patch: PatchText? = nil
  }

  /// A file shown as a notice, described from its raw entry alone.
  private func rawFile(_ entry: RawEntry, content: DiffFile.Content) -> PendingFile {
    let oldPath: String =
      switch entry.file.status {
      case let .renamed(from, _), let .copied(from, _): from
      default: entry.file.path
      }
    let old = entry.sourceMode == "000000"
      ? nil
      : FileSide(
        path: oldPath, mode: FileMode(octal: entry.sourceMode) ?? .regular,
        blob: ObjectID(validating: entry.sourceID).flatMap { $0.isNull ? nil : $0 })
    let new = entry.destinationMode == "000000"
      ? nil
      : FileSide(
        path: entry.file.path, mode: FileMode(octal: entry.destinationMode) ?? .regular,
        blob: ObjectID(validating: entry.destinationID).flatMap { $0.isNull ? nil : $0 })
    return PendingFile(path: entry.file.path, status: entry.file.status, old: old, new: new, content: content)
  }

  /// Both paths of a raw entry: excluding only one side of a rename would turn the other into a deletion.
  static func paths(of entry: RawEntry) -> [String] {
    switch entry.file.status {
    case let .renamed(from, _), let .copied(from, _): [from, entry.file.path]
    default: [entry.file.path]
    }
  }

  static func fileSize(_ path: String) -> Int? {
    var info = stat()
    return lstat(path, &info) == 0 ? Int(info.st_size) : nil
  }

  /// A file's sides and kind from its patch. Text files still need ``measureAndCount(_:sizes:catFile:cache:)``.
  private func pendingFile(_ patch: FilePatch, raw: RawEntry?) -> (file: PendingFile, patch: FilePatch) {
    let status: ChangedFile.Status =
      if patch.typeChanged {
        .typeChanged
      } else {
        switch patch.kind {
        case .added: .added
        case .deleted: .deleted
        case .modified: .modified
        case .renamed: .renamed(from: patch.oldPath ?? "", similarity: patch.similarity)
        case .copied: .copied(from: patch.oldPath ?? "", similarity: patch.similarity)
        }
      }

    // A pure rename or mode change has no index line, so its ids come from the raw listing.
    let rawOld = raw.flatMap { ObjectID(validating: $0.sourceID) }.flatMap { $0.isNull ? nil : $0 }
    let rawNew = raw.flatMap { ObjectID(validating: $0.destinationID) }.flatMap { $0.isNull ? nil : $0 }
    let oldBlob = patch.oldPath == nil ? nil : patch.oldBlob ?? rawOld
    var newBlob = patch.newPath == nil ? nil : patch.newBlob ?? rawNew
    if newBlob == nil, patch.newPath != nil, patch.hunks.isEmpty, !patch.isBinary { newBlob = oldBlob }
    let oldMode = patch.oldMode ?? raw.flatMap { FileMode(octal: $0.sourceMode) } ?? .regular
    let newMode = patch.newMode ?? raw.flatMap { FileMode(octal: $0.destinationMode) } ?? oldMode

    var file = PendingFile(
      path: patch.path, status: status,
      old: patch.oldPath.map { FileSide(path: $0, mode: oldMode, blob: oldBlob) },
      new: patch.newPath.map { FileSide(path: $0, mode: newMode, blob: newBlob) })
    if oldMode.isSubmodule || newMode.isSubmodule {
      file.content = .submodule
    } else if patch.isBinary {
      file.content = .binary
    } else {
      file.hunks = patch.hunks
    }
    return (file, patch)
  }

  /// Base blobs are read in batches of at most this many bytes, so a load never holds them all at once.
  static let baseReadBatchBytes = 32 << 20

  /// Counts text files' lines. Kept old sides are read in byte-bounded batches, counted, and offered to the
  /// cache, which keeps what fits.
  private func measureAndCount(
    _ files: [(file: PendingFile, patch: FilePatch)],
    sizes known: [ObjectID: Int?],
    catFile: CatFile,
    cache: ContentCache
  ) async throws(GitError) -> [PendingFile] {
    var result: [PendingFile] = []
    result.reserveCapacity(files.count)
    var toRead: [ObjectID: Int] = [:]
    var lineCounts: [ObjectID: Int] = [:]
    var missing = Set(files.compactMap { $0.patch.oldPath == nil || $0.file.hunks == nil ? nil : $0.file.old?.blob })
    missing.subtract(known.keys)
    var sizes = known
    if !missing.isEmpty { sizes.merge(try await catFile.sizes(of: Array(missing))) { first, _ in first } }

    for (var file, patch) in files {
      defer { result.append(file) }
      guard file.hunks != nil else { continue }
      if patch.oldPath != nil, let blob = file.old?.blob, (sizes[blob] ?? nil) == nil {
        file.hunks = nil
        file.content = .unavailable
        continue
      }
      if patch.oldPath != nil, patch.kind != .deleted, !patch.typeChanged, let blob = file.old?.blob {
        if let cached = cache[blob] {
          lineCounts[blob] = cached.lineCount
        } else {
          toRead[blob] = (sizes[blob] ?? nil) ?? 0
        }
      }
    }

    // Smallest first, in batches bounded by bytes.
    var batch: [ObjectID] = []
    var batchBytes = 0
    func readBatch() async throws(GitError) {
      guard !batch.isEmpty else { return }
      for (id, bytes) in try await catFile.contents(of: batch) {
        guard let bytes else { continue }
        let content = FileContent(id: id, decoding: bytes)
        lineCounts[id] = content.lineCount
        cache.insert(content)
      }
      batch.removeAll()
      batchBytes = 0
    }
    for (id, size) in toRead.sorted(by: { $0.value < $1.value }) {
      if batchBytes + size > Git.baseReadBatchBytes { try await readBatch() }
      batch.append(id)
      batchBytes += size
    }
    try await readBatch()

    for index in result.indices {
      guard result[index].hunks != nil else { continue }
      let patch = files[index].patch
      var oldLines = 0
      if patch.oldPath != nil {
        if patch.kind == .deleted || patch.typeChanged {
          oldLines = patch.hunks.reduce(0) { $0 + $1.oldCount }
        } else if let blob = result[index].old?.blob {
          guard let count = lineCounts[blob] else {
            result[index].hunks = nil
            result[index].content = .unavailable
            continue
          }
          oldLines = count
        }
      }
      result[index].old?.lineCount = oldLines
      result[index].new?.lineCount =
        patch.typeChanged
        ? patch.hunks.reduce(0) { $0 + $1.newCount }
        : oldLines + patch.hunks.reduce(0) { $0 + $1.newCount - $1.oldCount }
      if !patch.hunkBytes.isEmpty {
        result[index].patch = PatchText(
          hunks: patch.addedSectionHunkBytes ?? patch.hunkBytes, fromEmptyBase: patch.typeChanged)
      }
    }
    return result
  }

}

// MARK: - Untracked files

extension Git {
  struct UntrackedPaths: Sendable {
    var files: [String] = []
    var directories: [CollapsedDirectory] = []
  }

  struct CollapsedDirectory: Sendable {
    var path: String
    var fileCount: Int
    var byteCount: Int
  }

  /// Untracked files that are not ignored, with large wholly untracked directories collapsed.
  ///
  /// The first listing reports a wholly untracked directory as one entry ending in `/`. Each such directory
  /// is then listed on its own, and the listing stops as soon as it passes a limit, so a large
  /// `node_modules` costs little. A collapsed directory's counts are therefore lower bounds.
  func untrackedPaths(in repository: Repository) async throws(GitError) -> UntrackedPaths {
    let listing = Git.nullSeparated(
      try await output(
        ["ls-files", "-z", "--others", "--exclude-standard", "--directory", "--no-empty-directory"], in: repository))
    var result = UntrackedPaths()
    for path in listing {
      guard path.hasSuffix("/") else {
        result.files.append(path)
        continue
      }
      let counter = DirectoryCounter(topLevel: repository.topLevel)
      let output = try await run(
        ["ls-files", "-z", "--others", "--exclude-standard", "--", ":(top,literal)\(path)"], in: repository,
        stopWhen: { counter.consume($0) })
      guard output.status == 0 else {
        throw .commandFailed(arguments: ["ls-files"], status: output.status, message: output.standardErrorText)
      }
      if counter.isOverLimit || counter.files.isEmpty {
        // An empty listing is a nested repository, which git does not enter. It still appears.
        result.directories.append(
          CollapsedDirectory(path: String(path.dropLast()), fileCount: counter.count, byteCount: counter.bytes))
      } else {
        result.files += counter.files
      }
    }
    return result
  }

  /// The untracked files under a folder that the first listing leaves out, because the index names a file
  /// at the folder's path. A folder over the limits is collapsed, as any other is, and named with a trailing
  /// slash so its path differs from the deleted file's.
  func untrackedFiles(under folder: String, in repository: Repository) async throws(GitError) -> UntrackedPaths {
    let counter = DirectoryCounter(topLevel: repository.topLevel)
    let output = try await run(
      ["ls-files", "-z", "--others", "--exclude-standard", "--", ":(top,literal)\(folder)/"], in: repository,
      stopWhen: { counter.consume($0) })
    guard output.status == 0 else {
      throw .commandFailed(arguments: ["ls-files"], status: output.status, message: output.standardErrorText)
    }
    var result = UntrackedPaths()
    if counter.isOverLimit {
      result.directories.append(CollapsedDirectory(path: folder + "/", fileCount: counter.count, byteCount: counter.bytes))
    } else {
      result.files = counter.files
    }
    return result
  }

  static func isDirectory(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
  }

  /// Counts and measures a streamed `ls-files -z` listing until it passes a directory limit. Used only on the
  /// thread that reads the listing.
  final class DirectoryCounter: @unchecked Sendable {
    let topLevel: String
    private(set) var files: [String] = []
    private(set) var count = 0
    private(set) var bytes = 0
    private var partial: [UInt8] = []

    init(topLevel: String) {
      self.topLevel = topLevel
    }

    var isOverLimit: Bool {
      count > DiffLimits.untrackedDirectoryFiles || bytes > DiffLimits.untrackedDirectoryBytes
    }

    /// Takes newly read output. Returns true to stop the listing.
    func consume(_ data: Data) -> Bool {
      for byte in data {
        guard byte == 0 else {
          partial.append(byte)
          continue
        }
        let path = String(decoding: partial, as: UTF8.self)
        partial.removeAll(keepingCapacity: true)
        count += 1
        bytes += Git.fileSize(topLevel + "/" + path) ?? 0
        files.append(path)
        if isOverLimit { return true }
      }
      return false
    }
  }

  /// Reads untracked files on a worker thread, within the per-load byte budget.
  func untrackedFiles(
    _ paths: [String], in repository: Repository, like format: ObjectID, cache: ContentCache,
    budget: Int = DiffLimits.untrackedBytesPerLoad
  ) async -> [PendingFile] {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        var budget = budget
        let files = paths.map { self.untrackedFile($0, in: repository, like: format, cache: cache, budget: &budget) }
        continuation.resume(returning: files)
      }
    }
  }

  /// Reads an untracked file, hashing it in process as `hash-object --no-filters` would, writing nothing.
  /// A file over the size limit, or past the load's remaining budget, is too large.
  func untrackedFile(
    _ path: String, in repository: Repository, like format: ObjectID, cache: ContentCache, budget: inout Int
  ) -> PendingFile {
    var file = PendingFile(path: path, status: .untracked, old: nil, new: nil)
    let fullPath = repository.topLevel + "/" + path
    var info = stat()
    guard lstat(fullPath, &info) == 0 else {
      file.new = FileSide(path: path, mode: .regular, blob: nil)
      file.content = .unavailable
      return file
    }
    let isLink = (info.st_mode & S_IFMT) == S_IFLNK
    let mode: FileMode = isLink ? .symlink : (info.st_mode & 0o111) != 0 ? .executable : .regular
    file.new = FileSide(path: path, mode: mode, blob: nil)
    let size = Int(info.st_size)
    if !isLink, size > DiffLimits.fileBytes || size > budget {
      file.content = .tooLarge(byteCount: size)
      return file
    }
    guard let read = Git.readWorkingTreeFile(fullPath, isLink: isLink) else {
      file.content = .unavailable
      return file
    }
    guard let bytes = read.bytes else {
      // The file grew past the limit after it was measured.
      file.content = .tooLarge(byteCount: read.size)
      return file
    }
    budget -= bytes.count
    let blob = GitHash.blobID(bytes, like: format)
    file.new?.blob = blob
    if Git.looksBinary(bytes) {
      file.content = .binary
      return file
    }
    let content = FileContent(id: blob, decoding: bytes)
    cache.insert(content, workingTree: true)
    file.new?.lineCount = content.lineCount
    file.hunks =
      content.lineCount == 0
      ? []
      : [
        DiffDocumentBuilder.PatchHunk(
          oldStart: 0, oldCount: 0, newStart: 1, newCount: content.lineCount,
          lines: Array(repeating: .added, count: content.lineCount))
      ]
    return file
  }

  /// A file's bytes as git would store them without filters: a symlink's target, or the file's content.
  /// At most `limit` bytes are read. Past that, `bytes` is nil and `size` is a lower bound.
  static func readWorkingTreeFile(
    _ path: String, isLink: Bool, limit: Int = DiffLimits.fileBytes
  ) -> (bytes: [UInt8]?, size: Int)? {
    if isLink {
      var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
      let count = readlink(path, &buffer, buffer.count)
      guard count >= 0 else { return nil }
      return (buffer[0..<count].map { UInt8(bitPattern: $0) }, count)
    }
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    let data: Data
    do {
      data = try handle.read(upToCount: limit + 1) ?? Data()
    } catch {
      return nil
    }
    if data.count > limit { return (nil, data.count) }
    return (Array(data), data.count)
  }

  /// git's own test: a NUL byte in the first 8,000 bytes.
  static func looksBinary(_ bytes: [UInt8]) -> Bool {
    bytes.prefix(8_000).contains(0)
  }
}

// MARK: - Loading content

extension Git {
  /// Loads one side of a file's text. New working-tree sides are rebuilt from the base and the patch.
  public func content(
    _ request: ContentRequest,
    in repository: Repository,
    cache: ContentCache
  ) async throws -> FileContent {
    let file = request.file
    guard case .text = file.content, let side = file.side(request.side), let blob = side.blob else {
      throw DiffClientError.noContent(path: file.path, side: request.side)
    }
    if let cached = cache[blob] { return cached }

    let bytes: [UInt8]
    var workingTree = false
    if request.side == .old || request.comparison.head != .workingTree || (file.patch == nil && !file.isUntracked) {
      bytes = try await objectBytes(blob, path: file.path, in: repository)
    } else if file.isUntracked {
      guard let read = Git.readWorkingTreeFile(repository.topLevel + "/" + side.path, isLink: side.mode.isSymlink)?.bytes,
        GitHash.blobID(read, like: blob) == blob
      else { throw GitError.contentChanged(path: file.path) }
      bytes = read
      workingTree = true
    } else {
      guard let patch = file.patch else { throw GitError.rebuildMismatch(path: file.path) }
      var base: [UInt8] = []
      if !patch.fromEmptyBase, let oldBlob = file.old?.blob {
        if let cached = cache[oldBlob], cached.encoding == .utf8 {
          base = cached.bytes
        } else {
          base = try await objectBytes(oldBlob, path: file.path, in: repository)
        }
      }
      let rebuilt = try Rebuild.newSide(base: base, hunks: patch.hunks)
      guard GitHash.blobID(rebuilt, like: blob) == blob else { throw GitError.rebuildMismatch(path: file.path) }
      bytes = rebuilt
      workingTree = true
    }
    let content = FileContent(id: blob, decoding: bytes)
    cache.insert(content, workingTree: workingTree)
    return content
  }

  func objectBytes(_ id: ObjectID, path: String, in repository: Repository) async throws(GitError) -> [UInt8] {
    let result = try await run(["cat-file", "blob", id.rawValue], in: repository)
    guard result.status == 0 else { throw .contentUnavailable(path: path) }
    return Array(result.standardOutput)
  }
}

/// The order files appear in, in the sidebar and the diff: files at the top level first, then each
/// directory in turn, compared as Finder compares names.
public enum PathOrder {
  public static func areInIncreasingOrder(_ lhs: String, _ rhs: String) -> Bool {
    let left = (lhs as NSString).deletingLastPathComponent
    let right = (rhs as NSString).deletingLastPathComponent
    if left != right {
      if left.isEmpty != right.isEmpty { return left.isEmpty }
      return left.localizedStandardCompare(right) == .orderedAscending
    }
    return lhs.localizedStandardCompare(rhs) == .orderedAscending
  }
}

/// How a revision reads, in the order `resolve` reads it: `a...b` before `a..b`. An empty side is HEAD.
public enum RevisionForm: Equatable, Sendable {
  /// One commit, against its first parent.
  case commit(String)
  /// `a..b`: b against a.
  case range(String, String)
  /// `a...b`: b against the merge base of a and b.
  case mergeBase(String, String)

  public init(_ revision: String) {
    if let dots = revision.range(of: "...") {
      self = .mergeBase(
        String(revision[..<dots.lowerBound]).nonEmpty ?? "HEAD", String(revision[dots.upperBound...]).nonEmpty ?? "HEAD")
    } else if let dots = revision.range(of: "..") {
      self = .range(
        String(revision[..<dots.lowerBound]).nonEmpty ?? "HEAD", String(revision[dots.upperBound...]).nonEmpty ?? "HEAD")
    } else {
      self = .commit(revision)
    }
  }

  /// The revisions that must each name a commit.
  public var sides: [String] {
    switch self {
    case let .commit(side): [side]
    case let .range(left, right), let .mergeBase(left, right): [left, right]
    }
  }
}

extension String {
  fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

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
      let base: ResolvedComparison.Base
      if let commit = repository.head.commit {
        base = .commit(ObjectID(commit))
      } else {
        base = .emptyTree(try await emptyTree(in: repository))
      }
      return ResolvedComparison(comparison: comparison, base: base, head: comparison == .staged ? .index : .workingTree)

    case let .revision(revision):
      if let dots = revision.range(of: "...") {
        let left = String(revision[..<dots.lowerBound]).nonEmpty ?? "HEAD"
        let right = String(revision[dots.upperBound...]).nonEmpty ?? "HEAD"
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
        guard mergeBase.status == 0, let id = Git.lines(mergeBase.standardOutput).first else {
          throw .unknownRevision(revision)
        }
        return ResolvedComparison(
          comparison: comparison, base: .mergeBase(ObjectID(id), of: left, right), head: .commit(rightCommit))
      }
      if let dots = revision.range(of: "..") {
        let left = String(revision[..<dots.lowerBound]).nonEmpty ?? "HEAD"
        let right = String(revision[dots.upperBound...]).nonEmpty ?? "HEAD"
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
      }
      let head = try await commit(revision, in: repository)
      let parent = try await run(
        ["rev-parse", "--verify", "-q", "--end-of-options", head.rawValue + "^1"], in: repository)
      let base: ResolvedComparison.Base
      if parent.status == 0, let id = Git.lines(parent.standardOutput).first {
        base = .commit(ObjectID(id))
      } else {
        base = .emptyTree(try await emptyTree(in: repository))
      }
      return ResolvedComparison(comparison: comparison, base: base, head: .commit(head))

    case .pullRequest:
      throw .unsupportedComparison(comparison)
    }
  }

  func commit(_ revision: String, in repository: Repository) async throws(GitError) -> ObjectID {
    guard Git.isSafeRevision(revision) else { throw .unknownRevision(revision) }
    let result = try await run(
      ["rev-parse", "--verify", "-q", "--end-of-options", revision + "^{commit}"], in: repository)
    guard result.status == 0, let id = Git.lines(result.standardOutput).first else { throw .unknownRevision(revision) }
    return ObjectID(id)
  }

  static func isSafeRevision(_ revision: String) -> Bool {
    !revision.isEmpty && !revision.hasPrefix("-")
      && !revision.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }

  /// The empty tree in the repository's hash format. `hash-object` without `-w` writes nothing.
  func emptyTree(in repository: Repository) async throws(GitError) -> ObjectID {
    let arguments = ["hash-object", "-t", "tree", "/dev/null"]
    guard let id = Git.lines(try await output(arguments, in: repository)).first else {
      throw .unexpectedOutput(arguments: arguments)
    }
    return ObjectID(id)
  }

  func run(_ arguments: [String], in repository: Repository) async throws(GitError) -> SubprocessOutput {
    try await run(arguments, in: repository.topLevel, disablesFSMonitor: repository.disablesFSMonitor)
  }
}

// MARK: - Loading documents

extension Git {
  /// Builds the document for a comparison. Runs only read-only git commands.
  public func loadDocument(
    _ comparison: Comparison,
    in repository: Repository,
    generation: Int = 0,
    firstRowID: RowID = RowID(0),
    cache: ContentCache = ContentCache()
  ) async throws(GitError) -> DiffDocument {
    try await loadDocumentWithTimings(
      comparison, in: repository, generation: generation, firstRowID: firstRowID, cache: cache
    ).document
  }

  public func loadDocumentWithTimings(
    _ comparison: Comparison,
    in repository: Repository,
    generation: Int = 0,
    firstRowID: RowID = RowID(0),
    cache: ContentCache = ContentCache()
  ) async throws(GitError) -> (document: DiffDocument, timings: DocumentLoadTimings) {
    let clock = ContinuousClock()
    let start = clock.now
    var timings = DocumentLoadTimings()

    let resolved = try await resolve(comparison, in: repository)
    timings.resolve = start.duration(to: clock.now)

    // Plumbing only: porcelain `git diff` can rewrite the index (see docs/tech-stack.md, "Running git").
    var configuration: [String] = []
    var command: [String]
    var trees = [resolved.base.id.rawValue]
    switch resolved.head {
    case .workingTree:
      configuration = workingTreeConfiguration
      command = ["diff-index"]
    case .index:
      command = ["diff-index", "--cached"]
    case let .commit(id):
      command = ["diff-tree", "-r"]
      trees.append(id.rawValue)
    }
    var options = repository.renameDetection.flags + Git.diffFlags
    if let algorithm = repository.diffAlgorithm { options.append("--diff-algorithm=\(algorithm)") }
    let patchArguments = configuration + command + ["-p"] + options + trees + ["--"]
    let rawArguments = configuration + command + ["--raw", "-z", "--no-abbrev"] + options + trees + ["--"]

    let gitStart = clock.now
    async let patchOutput = output(patchArguments, in: repository)
    async let untrackedOutput = resolved.head == .workingTree ? untrackedPaths(in: repository) : UntrackedPaths()
    let patchData: Data
    let untracked: UntrackedPaths
    do {
      (patchData, untracked) = try await (patchOutput, untrackedOutput)
    } catch {
      throw Git.typed(error)
    }
    timings.git = gitStart.duration(to: clock.now)
    timings.patchBytes = patchData.count

    let parseStart = clock.now
    let patches = PatchParser.mergeTypeChanges(try PatchParser.parse(Array(patchData)))
    timings.parse = parseStart.duration(to: clock.now)

    // git prints no index line for a pure rename or a mode change. Only then is the raw listing needed,
    // for those files' blob ids.
    var raw: [String: RawEntry] = [:]
    if patches.contains(where: { $0.oldPath != nil && $0.oldBlob == nil && !$0.isBinary }) {
      let rawStart = clock.now
      let rawData = try await output(rawArguments, in: repository)
      raw = Dictionary(
        try Git.parseRaw(rawData, arguments: rawArguments).map { ($0.file.path, $0) },
        uniquingKeysWith: { first, _ in first })
      timings.git += rawStart.duration(to: clock.now)
    }

    let contentsStart = clock.now
    let catFile = try CatFile(git: self, directory: repository.topLevel, disablesFSMonitor: repository.disablesFSMonitor)
    var entries: [PendingFile] = []
    entries.reserveCapacity(patches.count + untracked.files.count + untracked.directories.count)
    do {
      let files = patches.map { pendingFile($0, raw: raw[$0.path]) }
      entries += try await measureAndCount(files, catFile: catFile, cache: cache)
    } catch {
      await catFile.close()
      throw Git.typed(error)
    }
    await catFile.close()
    for directory in untracked.directories {
      entries.append(
        PendingFile(
          path: directory.path, status: .untracked, old: nil,
          new: FileSide(path: directory.path, mode: .directory, blob: nil),
          content: .untrackedDirectory(fileCount: directory.fileCount, byteCount: directory.byteCount)))
    }
    for path in untracked.files {
      entries.append(untrackedFile(path, in: repository, like: resolved.base.id, cache: cache))
    }
    timings.contents = contentsStart.duration(to: clock.now)

    let buildStart = clock.now
    entries.sort { PathOrder.areInIncreasingOrder($0.path, $1.path) }
    var builder = DiffDocumentBuilder(comparison: resolved, generation: generation, firstRowID: firstRowID)
    builder.reserveCapacity(lines: patches.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }, files: entries.count)
    for entry in entries {
      if let hunks = entry.hunks {
        builder.appendTextFile(status: entry.status, old: entry.old, new: entry.new, hunks: hunks, patch: entry.patch)
      } else {
        builder.appendFile(status: entry.status, old: entry.old, new: entry.new, content: entry.content)
      }
    }
    let document = builder.build()
    timings.build = buildStart.duration(to: clock.now)
    timings.total = start.duration(to: clock.now)
    return (document, timings)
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

  /// A file's sides and kind from its patch. Text files still need ``measureAndCount(_:catFile:cache:)``.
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
    let rawOld = raw.flatMap { $0.sourceID.allSatisfy { $0 == "0" } ? nil : ObjectID($0.sourceID) }
    let rawNew = raw.flatMap { $0.destinationID.allSatisfy { $0 == "0" } ? nil : ObjectID($0.destinationID) }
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

  /// Checks text files against the size limit and counts their lines, reading base blobs in two
  /// pipelined batches: sizes, then the content of kept old sides, which goes into the cache.
  private func measureAndCount(
    _ files: [(file: PendingFile, patch: FilePatch)],
    catFile: CatFile,
    cache: ContentCache
  ) async throws(GitError) -> [PendingFile] {
    func needsBase(_ entry: (file: PendingFile, patch: FilePatch)) -> ObjectID? {
      guard entry.file.hunks != nil, entry.patch.oldPath != nil else { return nil }
      return entry.file.old?.blob
    }
    let sizes = try await catFile.sizes(of: Array(Set(files.compactMap(needsBase))))

    var result: [PendingFile] = []
    result.reserveCapacity(files.count)
    var toRead: Set<ObjectID> = []
    var lineCounts: [ObjectID: Int] = [:]
    for (var file, patch) in files {
      defer { result.append(file) }
      guard file.hunks != nil else { continue }
      var oldSize = 0
      if let blob = needsBase((file, patch)) {
        guard let size = sizes[blob] ?? nil else {
          file.hunks = nil
          file.content = .unavailable
          continue
        }
        oldSize = size
      }
      let (added, removed) = Git.hunkByteCounts(patch.hunkBytes)
      let newSize = patch.typeChanged ? added : max(0, oldSize + added - removed)
      if max(oldSize, newSize) > DiffLimits.fileBytes {
        file.hunks = nil
        file.content = .tooLarge(byteCount: max(oldSize, newSize))
        continue
      }
      if patch.oldPath != nil, patch.kind != .deleted, !patch.typeChanged, let blob = file.old?.blob {
        if let cached = cache[blob] { lineCounts[blob] = cached.lineCount } else { toRead.insert(blob) }
      }
    }

    let read = try await catFile.contents(of: Array(toRead))
    for (id, bytes) in read {
      guard let bytes else { continue }
      let content = FileContent(id: id, decoding: bytes)
      cache.insert(content)
      lineCounts[id] = content.lineCount
    }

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

  /// The bytes of added and removed lines, each with its newline.
  static func hunkByteCounts(_ hunks: [UInt8]) -> (added: Int, removed: Int) {
    var added = 0
    var removed = 0
    var lineStart = 0
    while lineStart < hunks.count {
      var lineEnd = lineStart
      while lineEnd < hunks.count, hunks[lineEnd] != 0x0A { lineEnd += 1 }
      switch hunks[lineStart] {
      case UInt8(ascii: "+"): added += lineEnd - lineStart
      case UInt8(ascii: "-"): removed += lineEnd - lineStart
      default: break
      }
      lineStart = lineEnd + 1
    }
    return (added, removed)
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
  /// The first listing reports a wholly untracked directory as one entry ending in `/`. The second lists
  /// the files inside those directories, which are then counted and measured.
  func untrackedPaths(in repository: Repository) async throws(GitError) -> UntrackedPaths {
    let listing = Git.nullSeparated(
      try await output(
        ["ls-files", "-z", "--others", "--exclude-standard", "--directory", "--no-empty-directory"], in: repository))
    var result = UntrackedPaths()
    var directories: [String] = []
    for path in listing {
      if path.hasSuffix("/") { directories.append(path) } else { result.files.append(path) }
    }
    guard !directories.isEmpty else { return result }

    var inside: [String: [String]] = [:]
    for start in stride(from: 0, to: directories.count, by: 500) {
      let chunk = directories[start..<min(start + 500, directories.count)]
      let files = Git.nullSeparated(
        try await output(
          ["ls-files", "-z", "--others", "--exclude-standard", "--"] + chunk.map { ":(top,literal)\($0)" },
          in: repository))
      for file in files {
        if let directory = chunk.first(where: { file.hasPrefix($0) }) { inside[directory, default: []].append(file) }
      }
    }
    for directory in directories {
      let files = inside[directory] ?? []
      var bytes = 0
      var info = stat()
      for file in files where lstat(repository.topLevel + "/" + file, &info) == 0 { bytes += Int(info.st_size) }
      if files.count > DiffLimits.untrackedDirectoryFiles || bytes > DiffLimits.untrackedDirectoryBytes || files.isEmpty {
        // An empty listing is a nested repository, which git does not enter. It still appears.
        result.directories.append(
          CollapsedDirectory(path: String(directory.dropLast()), fileCount: files.count, byteCount: bytes))
      } else {
        result.files += files
      }
    }
    return result
  }

  /// Reads an untracked file, hashing it in process as `hash-object --no-filters` would, writing nothing.
  func untrackedFile(_ path: String, in repository: Repository, like format: ObjectID, cache: ContentCache) -> PendingFile {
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
    if !isLink, Int(info.st_size) > DiffLimits.fileBytes {
      file.content = .tooLarge(byteCount: Int(info.st_size))
      return file
    }
    guard let bytes = Git.readWorkingTreeFile(fullPath, isLink: isLink) else {
      file.content = .unavailable
      return file
    }
    let blob = GitHash.blobID(bytes, like: format)
    file.new?.blob = blob
    if Git.looksBinary(bytes) {
      file.content = .binary
      return file
    }
    let content = FileContent(id: blob, decoding: bytes)
    cache.insert(content)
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
  static func readWorkingTreeFile(_ path: String, isLink: Bool) -> [UInt8]? {
    if isLink {
      var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
      let count = readlink(path, &buffer, buffer.count)
      guard count >= 0 else { return nil }
      return buffer[0..<count].map { UInt8(bitPattern: $0) }
    }
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return Array(data)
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
    if request.side == .old || request.comparison.head != .workingTree || (file.patch == nil && !file.isUntracked) {
      bytes = try await objectBytes(blob, path: file.path, in: repository)
    } else if file.isUntracked {
      guard let read = Git.readWorkingTreeFile(repository.topLevel + "/" + side.path, isLink: side.mode.isSymlink),
        GitHash.blobID(read, like: blob) == blob
      else { throw GitError.contentChanged(path: file.path) }
      bytes = read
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
    }
    let content = FileContent(id: blob, decoding: bytes)
    cache.insert(content)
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

extension String {
  fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

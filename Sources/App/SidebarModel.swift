import Foundation
import Git
import Observation
import ReviewStore

/// One file as the sidebar lists it.
struct SidebarFile: Identifiable, Hashable {
  var path: String
  var status: ChangedFile.Status
  /// Lines added and removed, for files shown as text. Nil for a file shown as a notice.
  var counts: LineCounts?
  /// What stands in for counts when there are none, such as "Binary".
  var kind: String?
  /// The version a viewed mark must match, as ``ViewedFile/version(of:)`` spells it.
  var version: String

  var id: String { path }
  var name: String { (path as NSString).lastPathComponent }
  var directory: String { (path as NSString).deletingLastPathComponent }

  /// The file's type for the type filter: its extension in lower case, or its name when it has none, such
  /// as `Makefile`.
  var type: String {
    let ext = (name as NSString).pathExtension.lowercased()
    return ext.isEmpty ? name : ext
  }

  init(path: String, status: ChangedFile.Status, counts: LineCounts? = nil, kind: String? = nil, version: String = "") {
    self.path = path
    self.status = status
    self.counts = counts
    self.kind = kind
    self.version = version
  }

  init(_ file: DiffFile, counts: LineCounts) {
    path = file.path
    status = file.status
    version = ViewedFile.version(of: file)
    switch file.content {
    case .text:
      self.counts = counts
    case .binary: kind = file.imageFormat == nil ? "Binary" : "Image"
    case .tooLarge: kind = "Too large"
    case .untrackedDirectory: kind = "Folder"
    case .unmerged: kind = "Conflict"
    case .submodule: kind = "Submodule"
    case .unavailable: kind = "Not local"
    case .lfs: kind = file.imageFormat == nil ? "LFS" : "Image"
    case let .generated(added, removed):
      self.counts = LineCounts(added: added, removed: removed)
      kind = "Generated"
    }
  }
}

/// The sidebar's files: grouped by directory or as a full tree, filtered by name and type, with their line
/// counts and viewed marks (see docs/ux.md, "Sidebar").
///
/// Files keep the document's order, which is also the diff's order, so the sidebar and the diff list files
/// the same way. Groups appear in the order of their first file.
@MainActor
@Observable
final class SidebarModel {
  struct Group: Identifiable, Equatable {
    var directory: String
    var files: [SidebarFile]
    var id: String { directory }
  }

  /// A folder or a file in the full-depth tree.
  struct Node: Identifiable, Equatable {
    /// A file's path, or a folder's path with a trailing slash, so the two never collide.
    var id: String
    var name: String
    var file: SidebarFile?
    var children: [Node]?
  }

  var files: [SidebarFile] = [] {
    didSet { arrange() }
  }
  var repositoryName = ""
  /// Shows only files whose path contains this, ignoring case.
  var filterText = "" {
    didSet { arrange() }
  }
  /// Shows only files of these types. Empty shows every type.
  var filterTypes: Set<String> = [] {
    didSet { arrange() }
  }
  /// Whether the sidebar shows a full-depth tree, from the user's setting. Only that arrangement is built.
  var showsFullTree = false {
    didSet { if showsFullTree != oldValue { arrange() } }
  }
  /// The files that pass the filter, in order, then grouped by folder, or as a full-depth tree, whichever
  /// the sidebar shows. They are worked out when the files, the filter, or the arrangement change, not on
  /// every redraw: at 5,000 files each took 12 to 15 ms in a Debug build, and the sidebar redraws for every
  /// live-update mark.
  private(set) var visibleFiles: [SidebarFile] = []
  private(set) var groups: [Group] = []
  private(set) var tree: [Node] = []
  /// Whether this sidebar keeps viewed marks. The changes since a round show none.
  var showsViewedMarks = false
  /// The version each viewed file was marked at, by path.
  var viewedVersions: [String: String] = [:]
  /// Files that just updated, each with the mark that set it, so an older mark's expiry leaves a newer one.
  private(set) var updatedFiles: [String: Int] = [:]
  @ObservationIgnored private var nextMark = 0

  /// The sidebar's files for a document: paths, status, line counts, and versions.
  func update(from document: DiffDocument) {
    let counts = document.lineCounts()
    files = document.files.enumerated().map { SidebarFile($0.element, counts: counts[$0.offset]) }
  }

  // MARK: Updated marks

  /// Marks files as just updated, and returns the marks so they can be cleared later.
  func markUpdated(_ paths: [String]) -> [String: Int] {
    var marks: [String: Int] = [:]
    for path in paths {
      nextMark += 1
      updatedFiles[path] = nextMark
      marks[path] = nextMark
    }
    return marks
  }

  /// Clears marks, unless a later update set them again.
  func clearUpdateMarks(_ marks: [String: Int]) {
    for (path, mark) in marks where updatedFiles[path] == mark { updatedFiles[path] = nil }
  }

  func isUpdated(_ path: String) -> Bool { updatedFiles[path] != nil }

  // MARK: Viewed marks

  /// Whether a file is marked viewed at the version it is now. A file that changed since loses its mark.
  func isViewed(_ file: SidebarFile) -> Bool {
    showsViewedMarks && viewedVersions[file.path] == file.version
  }

  // MARK: Filtering

  var isFiltering: Bool { !filterText.isEmpty || !filterTypes.isEmpty }

  private func arrange() {
    let text = filterText.trimmingCharacters(in: .whitespaces)
    visibleFiles =
      isFiltering
      ? files.filter { file in
        (filterTypes.isEmpty || filterTypes.contains(file.type))
          && (text.isEmpty || file.path.localizedCaseInsensitiveContains(text))
      } : files
    if showsFullTree {
      tree = Self.tree(of: visibleFiles)
      groups = []
    } else {
      groups = Self.groups(of: visibleFiles)
      tree = []
    }
  }

  /// Each type among the files, with how many files have it, most common first.
  var types: [(type: String, count: Int)] {
    var counts: [String: Int] = [:]
    for file in files { counts[file.type, default: 0] += 1 }
    return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
  }

  func toggleType(_ type: String) {
    if filterTypes.contains(type) { filterTypes.remove(type) } else { filterTypes.insert(type) }
  }

  func clearFilter() {
    filterText = ""
    filterTypes = []
  }

  // MARK: Grouping

  private static func groups(of visibleFiles: [SidebarFile]) -> [Group] {
    var groups: [Group] = []
    var indexOfDirectory: [String: Int] = [:]
    for file in visibleFiles {
      let directory = file.directory
      if let index = indexOfDirectory[directory] {
        groups[index].files.append(file)
      } else {
        indexOfDirectory[directory] = groups.count
        groups.append(Group(directory: directory, files: [file]))
      }
    }
    return groups
  }

  func title(for group: Group) -> String {
    group.directory.isEmpty ? repositoryName : group.directory
  }

  /// The visible files as a full-depth tree of folders, in the files' order: a folder appears where its first
  /// file does.
  private static func tree(of visibleFiles: [SidebarFile]) -> [Node] {
    final class Folder {
      var name: String
      var path: String
      var entries: [Entry] = []
      var folders: [String: Folder] = [:]
      init(name: String, path: String) {
        self.name = name
        self.path = path
      }
      enum Entry {
        case file(SidebarFile)
        case folder(Folder)
      }
      func node() -> Node {
        Node(
          id: path + "/", name: name, file: nil,
          children: entries.map { entry in
            switch entry {
            case let .file(file): Node(id: file.path, name: file.name, file: file, children: nil)
            case let .folder(folder): folder.node()
            }
          })
      }
    }
    let root = Folder(name: "", path: "")
    for file in visibleFiles {
      var folder = root
      for component in file.path.split(separator: "/").dropLast().map(String.init) {
        if let next = folder.folders[component] {
          folder = next
        } else {
          let next = Folder(name: component, path: folder.path.isEmpty ? component : folder.path + "/" + component)
          folder.folders[component] = next
          folder.entries.append(.folder(next))
          folder = next
        }
      }
      folder.entries.append(.file(file))
    }
    return root.node().children ?? []
  }



  // MARK: Footer

  /// The comparison's totals: files, untracked files, and lines added and removed by files shown as text.
  var summary: String {
    let untracked = files.filter { $0.status == .untracked }.count
    var text = files.count == 1 ? "1 changed file" : "\(files.count) changed files"
    if untracked > 0 { text += ", \(untracked) untracked" }
    let added = files.reduce(0) { $0 + ($1.counts?.added ?? 0) }
    let removed = files.reduce(0) { $0 + ($1.counts?.removed ?? 0) }
    if added > 0 || removed > 0 { text += ", +\(added.formatted()) \u{2212}\(removed.formatted())" }
    return text
  }

  /// What the filter leaves showing, or nil when nothing is filtered.
  var filterSummary: String? {
    guard isFiltering else { return nil }
    return "Showing \(visibleFiles.count) of \(files.count)"
  }

  /// How many files are marked viewed at their current version.
  var viewedCount: Int { files.count(where: isViewed) }
}

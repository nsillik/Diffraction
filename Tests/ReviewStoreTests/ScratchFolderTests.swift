import Foundation
import Testing

@testable import ReviewStore

/// Scratch object folders for the changes since a round are removed at quit, and abandoned ones at launch
/// (issue #27).
@Suite struct ScratchFolderTests {
  let root = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("ScratchFolderTests-\(UUID().uuidString)", isDirectory: true)

  @Test func quittingRemovesThisProcesssFolders() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try ScratchObjects(root: root)
    let second = try ScratchObjects(root: root)
    let mine = root.appendingPathComponent(String(getpid()))
    #expect(first.directory.path.hasPrefix(mine.path))
    #expect(FileManager.default.fileExists(atPath: second.directory.path))

    ScratchObjects.removeThisProcessFolder(root: root)

    #expect(!FileManager.default.fileExists(atPath: mine.path))
  }

  @Test func launchingRemovesFoldersOfProcessesThatAreGone() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func folder(_ name: String, modified: Date? = nil) throws -> URL {
      let url = root.appendingPathComponent(name, isDirectory: true)
      try manager.createDirectory(at: url, withIntermediateDirectories: true)
      if let modified { try manager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
      return url
    }
    let mine = try ScratchObjects(root: root)
    // No process has an id this large.
    let gone = try folder("99999999")
    // Launchd is always running.
    let running = try folder("1")
    let oldUnowned = try folder(UUID().uuidString, modified: now.addingTimeInterval(-2 * 24 * 60 * 60))
    let recentUnowned = try folder(UUID().uuidString, modified: now.addingTimeInterval(-60))

    ScratchObjects.removeAbandonedFolders(root: root, now: now)

    #expect(manager.fileExists(atPath: mine.directory.path))
    #expect(!manager.fileExists(atPath: gone.path))
    #expect(manager.fileExists(atPath: running.path))
    #expect(!manager.fileExists(atPath: oldUnowned.path))
    #expect(manager.fileExists(atPath: recentUnowned.path))
  }
}

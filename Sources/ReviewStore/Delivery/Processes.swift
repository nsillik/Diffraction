import Darwin
import Foundation

/// This user's processes, as libproc describes them: their names, parents, and the files they hold open.
///
/// Codex has no list of its CLI sessions, so a live session is found as a `codex` process that holds its session
/// file open (see docs/agentic-features.md, "Codex sessions"). libproc answers without running `lsof`.
public enum Processes {
  /// Every process id, or none if the list cannot be read.
  public static func all() -> [Int32] {
    let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard needed > 0 else { return [] }
    // Room for processes started between the two calls.
    var buffer = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 64)
    let bytes = buffer.withUnsafeMutableBytes {
      proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
    }
    guard bytes > 0 else { return [] }
    return buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
  }

  /// A process's short name, such as `codex`, or nil if it has gone or is not this user's.
  public static func name(_ pid: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
    guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
  }

  /// A process's parent, or nil if it has gone.
  public static func parent(_ pid: Int32) -> Int32? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Int32(info.pbi_ppid)
  }

  /// The paths of the files a process holds open. Sockets, pipes, and the like are left out.
  public static func openFiles(_ pid: Int32) -> [String] {
    let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard needed > 0 else { return [] }
    let stride = MemoryLayout<proc_fdinfo>.stride
    var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
    let bytes = descriptors.withUnsafeMutableBytes {
      proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
    }
    guard bytes > 0 else { return [] }
    var paths: [String] = []
    for descriptor in descriptors.prefix(Int(bytes) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
      var info = vnode_fdinfowithpath()
      let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
      guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
      let path = withUnsafeBytes(of: info.pvip.vip_path) { buffer in
        String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
      }
      if !path.isEmpty { paths.append(path) }
    }
    return paths
  }

  /// The path of a process's executable, or nil if it has gone.
  public static func executable(_ pid: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
  }

  /// A process's arguments, its executable's name first, or none if they cannot be read. Only this user's
  /// processes can be read.
  public static func arguments(_ pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
    return parseArguments(Array(buffer.prefix(size)))
  }

  /// Parses `KERN_PROCARGS2`: the argument count, the executable path, padding, then the arguments, each
  /// ending in a zero byte.
  static func parseArguments(_ bytes: [UInt8]) -> [String] {
    guard bytes.count > 4 else { return [] }
    let count = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
    var index = 4
    // The executable path, then the zero bytes that pad it.
    while index < bytes.count, bytes[index] != 0 { index += 1 }
    while index < bytes.count, bytes[index] == 0 { index += 1 }
    var arguments: [String] = []
    while arguments.count < count, index < bytes.count {
      let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
      arguments.append(String(decoding: bytes[index..<end], as: UTF8.self))
      index = end + 1
    }
    return arguments
  }

  /// The nearest of a process's ancestors, from its parent up, that `matches` picks, with what it said.
  public static func nearestAncestor<Match>(of pid: Int32, matching matches: (Int32) -> Match?) -> Match? {
    var current = pid
    // A cycle cannot happen, but a process list read while it changes is bounded all the same.
    for _ in 0..<64 {
      guard let parent = parent(current), parent > 1 else { return nil }
      if let match = matches(parent) { return match }
      current = parent
    }
    return nil
  }
}

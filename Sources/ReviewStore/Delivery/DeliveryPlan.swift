import Darwin
import Foundation

/// Where "Send to agent" delivers a review's prompt (see docs/agentic-features.md, "Choosing the session").
///
/// 1. The session the review is tied to: the one that launched the window, the first that read the review, or
///    the user's choice. It must still be live, with its directory inside the worktree.
/// 2. Otherwise the live sessions whose directory is inside the worktree, and not inside a nested worktree or
///    repository: one is pushed to, several are offered in a picker, and none means the prompt is copied. If the
///    user chose a session that has gone, they are asked again.
///
/// Claude Code and Codex sessions are listed together, and the same rules apply to both. A push also needs a
/// tested version of the session's agent, and for Claude Code, a socket. Any failure copies the prompt.
public enum DeliveryPlan: Equatable, Sendable {
  case push(LiveSession)
  case choose([LiveSession])
  case copy(CopyReason)

  /// Picks the target. Paths must be canonical, with symlinks resolved.
  public static func plan(
    tiedSession: String?, tie: AgentTie?, live: [LiveSession], worktree: String,
    hasGitEntry: (String) -> Bool = DeliveryPlan.hasGitEntry
  ) -> DeliveryPlan {
    if tie == .user && tiedSession == nil { return .copy(.userChoseCopy) }
    let candidates = candidates(live: live, worktree: worktree, hasGitEntry: hasGitEntry)
    if let tiedSession, let session = candidates.first(where: { $0.id == tiedSession }) { return .push(session) }
    // The session the user chose has gone, so the user chooses again rather than Send guessing.
    if tie == .user, !candidates.isEmpty { return .choose(candidates) }
    switch candidates.count {
    case 0: return .copy(.noSession)
    case 1: return .push(candidates[0])
    default: return .choose(candidates)
    }
  }

  /// Live sessions working inside the worktree, the most recently active first.
  ///
  /// A session in a nested worktree or repository, such as `.claude/worktrees/x` inside the checkout, works on
  /// other changes, so it does not count. `hasGitEntry` says whether a folder holds a `.git` file or folder;
  /// it reads the disk unless a test replaces it.
  public static func candidates(
    live: [LiveSession], worktree: String, hasGitEntry: (String) -> Bool = DeliveryPlan.hasGitEntry
  ) -> [LiveSession] {
    live.filter { isInside($0.cwd, worktree) && !isNested($0.cwd, below: worktree, hasGitEntry: hasGitEntry) }
      .sorted { ($0.updatedAt ?? $0.startedAt ?? .distantPast) > ($1.updatedAt ?? $1.startedAt ?? .distantPast) }
  }

  /// Whether a folder below `root`, down to `path` itself, holds a `.git` entry, which makes `path` part of
  /// another worktree or repository.
  public static func isNested(_ path: String, below root: String, hasGitEntry: (String) -> Bool) -> Bool {
    let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
    guard path != root, isInside(path, root) else { return false }
    var folder = root == "/" ? "" : root
    for component in path.dropFirst(folder.count + 1).split(separator: "/") {
      folder += "/" + component
      if hasGitEntry(folder) { return true }
    }
    return false
  }

  /// Whether a folder holds a `.git` file or folder, without following a link.
  public static func hasGitEntry(_ folder: String) -> Bool {
    var info = stat()
    return lstat(folder + "/.git", &info) == 0
  }

  /// Whether `path` is `root` or inside it.
  public static func isInside(_ path: String, _ root: String) -> Bool {
    let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
    return path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
  }

  /// How to reach a session once it is chosen, or why the prompt is copied instead.
  ///
  /// - The version comes from the session (Claude Code's registry entry, or Codex's session file), or else the
  ///   installed agent. Outside the agent's tested range, the prompt is copied, unless the user allowed untested
  ///   versions.
  /// - Claude Code's socket comes from the registry entry, or else from what the session reported to
  ///   Diffraction. Codex takes the message on its queue, by thread id, under the `CODEX_HOME` that holds the
  ///   session's file.
  /// - `pushRoot`, set in development, refuses any session working outside it.
  public static func route(
    for session: LiveSession, known: AgentSession?, installedVersion: AgentVersion?, allowsUntestedVersions: Bool,
    pushRoot: String?
  ) -> Result<PushRoute, CopyReason> {
    if let pushRoot, !isInside(session.cwd, pushRoot) { return .failure(.outsidePushRoot(session.cwd)) }
    guard let version = session.version ?? installedVersion else { return .failure(.unknownVersion(session.agent)) }
    if !session.agent.testedVersions.contains(version) && !allowsUntestedVersions {
      return .failure(.untestedVersion(session.agent, version))
    }
    switch session.agent {
    case .claudeCode:
      guard let socket = session.socketPath ?? known?.socketPath else { return .failure(.noSocket) }
      return .success(.inbox(socketPath: socket, pid: session.pid))
    case .codex:
      return .success(.codexQueue(thread: session.id, codexHome: session.configDirectory))
    }
  }
}

/// Why a send copied the prompt instead of pushing it.
public enum CopyReason: Error, Equatable, Sendable {
  /// The user chose to copy the prompt for this review.
  case userChoseCopy
  /// No live agent session works in the worktree.
  case noSession
  /// The user closed the session picker without choosing.
  case noChoice
  /// No agent's sessions could be listed, such as when `claude agents` fails.
  case sessionsUnavailable(String)
  case untestedVersion(AgentKind, AgentVersion)
  case unknownVersion(AgentKind)
  /// The Claude Code session has no inbox socket.
  case noSocket
  /// `DIFFRACTION_PUSH_ROOT` is set and the session works outside it.
  case outsidePushRoot(String)
  case pushFailed(String)

  /// A sentence for the footer, after "The prompt is on the clipboard".
  public var explanation: String {
    switch self {
    case .userChoseCopy: "You chose to copy the prompt for this review."
    case .noSession: "No agent session is working in this worktree."
    case .noChoice: "No session was chosen."
    case let .sessionsUnavailable(detail): detail
    case let .untestedVersion(agent, version):
      "\(agent.displayName) \(version) is outside the versions Diffraction has tested for live push (\(agent.testedVersionsDescription))."
    case let .unknownVersion(agent): "The session's \(agent.displayName) version is unknown."
    case .noSocket: "The Claude Code session has no inbox socket."
    case let .outsidePushRoot(cwd): "The session works in \(cwd), outside DIFFRACTION_PUSH_ROOT."
    case let .pushFailed(detail): "The push failed. \(detail)"
    }
  }
}

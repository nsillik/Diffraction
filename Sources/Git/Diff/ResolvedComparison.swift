import Foundation

/// A ``Comparison`` with both sides pinned to what git compared.
///
/// ``Comparison`` is what the user asked for, as the URL scheme carries it. This is what it resolved to
/// when the document was built. The base never moves while a document exists. A refresh resolves again.
public struct ResolvedComparison: Hashable, Sendable {
  /// What the user asked for.
  public var comparison: Comparison
  /// The old side: a commit, or the empty tree when there is nothing to compare against.
  public var base: Base
  /// The new side.
  public var head: Head

  public init(comparison: Comparison, base: Base, head: Head) {
    self.comparison = comparison
    self.base = base
    self.head = head
  }

  public enum Base: Hashable, Sendable {
    /// A commit. For a single commit this is its first parent.
    case commit(ObjectID)
    /// The merge base of two revisions, for `a...b` ranges.
    case mergeBase(ObjectID, of: String, String)
    /// The empty tree, in the repository's hash format. Used for a root commit or an unborn HEAD.
    case emptyTree(ObjectID)

    /// The tree-ish that git compares against.
    public var id: ObjectID {
      switch self {
      case let .commit(id), let .mergeBase(id, _, _), let .emptyTree(id): id
      }
    }
  }

  public enum Head: Hashable, Sendable {
    /// A commit, for commit and range comparisons.
    case commit(ObjectID)
    /// The index, for the staged comparison.
    case index
    /// The working tree, including untracked files that are not ignored.
    case workingTree
  }
}

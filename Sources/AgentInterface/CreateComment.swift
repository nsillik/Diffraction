import Foundation
import Git
import ReviewStore

/// Without an explicit review, an agent starts or joins the working-tree review in its current repository.
public struct CommentTarget: Equatable, Sendable {
  var reviewID: ReviewID?
  var path: String?
  var lines: ClosedRange<Int>?
  var side: CommentSide

  init(reviewID: ReviewID?, path: String?, line: Int?, endLine: Int?, side: String?) throws(AgentError) {
    if let path, path.isEmpty || path.hasPrefix("/") || path.utf8.contains(0)
      || path.split(separator: "/").contains("..")
    {
      throw .other("Use a repository-relative path from the diff.")
    }
    guard let parsed = CommentSide(rawValue: side ?? "new") else { throw .other("Side must be old or new.") }
    if let line {
      guard path != nil, line > 0, (endLine ?? line) >= line else {
        throw .other("Specify a file and a positive line range in increasing order.")
      }
      lines = line...(endLine ?? line)
    } else if side != nil || endLine != nil {
      throw .other("A side or end line needs a starting line.")
    }
    self.reviewID = reviewID
    self.path = path
    self.side = parsed
  }
}

public struct CreatedComment: Encodable, Sendable {
  public var reviewID: String
  public var commentID: String

  enum CodingKeys: String, CodingKey {
    case reviewID = "review_id"
    case commentID = "comment_id"
  }

  var message: String { "Created \(commentID) in \(reviewID). Waiting for the user." }
}

extension AgentReviews {
  func createComment(_ target: CommentTarget, body: String) async throws(AgentError) -> CreatedComment {
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw .other("A comment needs some text.")
    }
    guard body.utf8.count <= ReviewStore.maximumBodyBytes else {
      throw .other("A comment can be at most \(ReviewStore.maximumBodyBytes / 1024) KB.")
    }
    let store = try await openStore()
    let author = current()
    guard case .agent = author.participant else { throw .notAllowed("An agent session is required.") }
    let review: Review
    let anchor: CommentAnchor
    if let id = target.reviewID {
      review = try await call { try await store.review(id) }
      guard review.closedAt == nil else { throw .notAllowed("This review is closed.") }
      if let path = target.path {
        guard let git, let comparison = review.parsedComparison else { throw .other("Cannot load this comparison.") }
        var repository = try await call { try await git.locateRepository(at: review.worktree) }
        repository.applyReviewBase(review, store: store)
        anchor = try await target.anchor(path: path, git: git, repository: repository, comparison: comparison)
      } else {
        anchor = .review
      }
    } else {
      guard let git, var repository = await currentRepository() else {
        throw .other("Run from a Git worktree or specify a review id.")
      }
      let key = ReviewKey(repository: repository, comparison: .workingTree)
      let existing = try await call { try await store.draftReview(for: key) }
      if let existing { repository.applyReviewBase(existing, store: store) }
      let resolved = try await call { try await git.resolve(.workingTree, in: repository) }
      // Validate before starting a review so a bad path or range cannot pin a new base.
      if let path = target.path {
        anchor = try await target.anchor(path: path, git: git, repository: repository, comparison: .workingTree, resolved: resolved)
      } else {
        anchor = .review
      }
      if let existing {
        review = existing
      } else {
        review = try await call {
          try await store.startReview(for: key, base: resolved.base.id, launchedBy: author.session)
        }
        guard review.base == resolved.base.id.rawValue else { throw .other("The review base changed. Retry the comment.") }
      }
    }
    let comment = try await call { try await store.addComment(anchor, body: body, to: review, by: author.participant) }
    return CreatedComment(reviewID: review.id.description, commentID: comment.id.description)
  }
}

extension Repository {
  mutating func applyReviewBase(_ review: Review, store: ReviewStore) {
    guard review.parsedComparison == .workingTree || review.parsedComparison == .staged,
      let base = ObjectID(validating: review.base)
    else { return }
    pinnedBase = base
    let folder = store.objects.directory(for: review)
    if store.objects.contains(base, in: folder) { objectDirectories = [folder.path] }
  }
}

extension CommentTarget {
  func anchor(
    path: String, git: Git, repository: Repository, comparison: Comparison, resolved: ResolvedComparison? = nil
  ) async throws(AgentError) -> CommentAnchor {
    var repository = repository
    repository.shownGeneratedPaths = [path]
    let cache = ContentCache()
    do {
      let document: DiffDocument
      if let resolved {
        document = try await git.loadDocument(resolved: resolved, in: repository, cache: cache)
      } else {
        document = try await git.loadDocument(comparison, in: repository, cache: cache)
      }
      let matches = document.files.filter { $0.path == path && (lines == nil || $0.side(side.diffSide) != nil) }
      guard matches.count == 1, let file = matches.first else {
        throw AgentError.other("Choose a unique file and side in the diff. For renames use the destination path.")
      }
      guard let lines else { return .file(path: file.path) }
      guard case .text = file.content else { throw AgentError.other("This file has no text. Leave a file comment instead.") }
      let content = try await git.content(
        ContentRequest(comparison: document.comparison, file: file, side: side.diffSide), in: repository, cache: cache)
      guard lines.upperBound <= content.lineCount else {
        throw AgentError.other("The \(side.rawValue) side of \(path) has \(content.lineCount) lines.")
      }
      return .lines(path: file.path, side: side, lines: lines, content: content)
    } catch let error as AgentError {
      throw error
    } catch {
      throw .other(error.localizedDescription)
    }
  }
}

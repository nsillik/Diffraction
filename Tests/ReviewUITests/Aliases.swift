@testable import ReviewStore

/// `Comment` without the Testing module in scope, where it is ambiguous with `Testing.Comment`.
typealias StoreComment = Comment

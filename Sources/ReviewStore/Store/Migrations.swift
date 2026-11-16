import Foundation
import SQLiteData

/// The database schema and its migrations. Only the app runs them (see docs/tech-stack.md, "Cross-process
/// changes").
///
/// Every migration ends by setting `PRAGMA user_version` to its number, so any process can check the schema
/// in one statement. Migrations that may have reached a user's database are never edited.
enum Schema {
  /// The schema this build reads and writes.
  static let version = 1

  static func migrator() -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("1: reviews, rounds, comments, and replies") { db in
      try #sql(
        """
        CREATE TABLE "reviews" (
          "id" INTEGER PRIMARY KEY AUTOINCREMENT,
          "repositoryKey" TEXT NOT NULL,
          "commonDirectory" TEXT NOT NULL,
          "worktree" TEXT NOT NULL,
          "comparison" TEXT NOT NULL,
          "base" TEXT NOT NULL,
          "objectFormat" TEXT NOT NULL CHECK ("objectFormat" IN ('sha1', 'sha256')),
          "createdAt" TEXT NOT NULL,
          "closedAt" TEXT
        ) STRICT
        """
      )
      .execute(db)
      // One draft per comparison: at most one open review for each comparison in each worktree.
      try #sql(
        """
        CREATE UNIQUE INDEX "reviews_open_comparison"
        ON "reviews" ("commonDirectory", "worktree", "comparison") WHERE "closedAt" IS NULL
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "rounds" (
          "id" INTEGER PRIMARY KEY AUTOINCREMENT,
          "reviewID" INTEGER NOT NULL REFERENCES "reviews"("id") ON DELETE CASCADE,
          "number" INTEGER NOT NULL CHECK ("number" >= 1),
          "sentAt" TEXT NOT NULL,
          "headCommit" TEXT,
          "snapshotTree" TEXT,
          "pickedUpAt" TEXT,
          "pickedUpBy" TEXT,
          UNIQUE ("reviewID", "number")
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "comments" (
          "id" INTEGER PRIMARY KEY AUTOINCREMENT,
          "reviewID" INTEGER NOT NULL REFERENCES "reviews"("id") ON DELETE CASCADE,
          -- A sent comment never becomes a draft again: a round cannot be deleted from under its comments.
          -- The check waits for the commit, so deleting a whole review, which cascades to both, still works.
          "roundID" INTEGER REFERENCES "rounds"("id") ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED,
          "scope" TEXT NOT NULL CHECK ("scope" IN ('line', 'file', 'review')),
          "path" TEXT,
          "side" TEXT CHECK ("side" IN ('old', 'new')),
          "startLine" INTEGER,
          "endLine" INTEGER,
          "quotedLines" TEXT,
          "fileVersion" TEXT,
          "body" TEXT NOT NULL CHECK ("body" <> ''),
          "status" TEXT NOT NULL CHECK ("status" IN ('open', 'addressed', 'resolved')),
          "author" TEXT NOT NULL CHECK ("author" IN ('user', 'agent')),
          "authorSession" TEXT,
          "createdAt" TEXT NOT NULL,
          "updatedAt" TEXT NOT NULL,
          -- Each scope uses exactly its own columns. A file comment may keep its file's content later.
          CHECK (
            ("scope" = 'review' AND "path" IS NULL AND "side" IS NULL AND "startLine" IS NULL
              AND "endLine" IS NULL AND "quotedLines" IS NULL AND "fileVersion" IS NULL)
            OR ("scope" = 'file' AND "path" IS NOT NULL AND "side" IS NULL AND "startLine" IS NULL
              AND "endLine" IS NULL AND "quotedLines" IS NULL)
            OR ("scope" = 'line' AND "path" IS NOT NULL AND "side" IS NOT NULL
              AND "startLine" IS NOT NULL AND "endLine" IS NOT NULL AND "startLine" >= 1
              AND "endLine" >= "startLine" AND "quotedLines" IS NOT NULL AND "fileVersion" IS NOT NULL)
          )
        ) STRICT
        """
      )
      .execute(db)
      try #sql(#"CREATE INDEX "comments_review" ON "comments" ("reviewID")"#).execute(db)

      try #sql(
        """
        CREATE TABLE "replies" (
          "id" INTEGER PRIMARY KEY AUTOINCREMENT,
          "commentID" INTEGER NOT NULL REFERENCES "comments"("id") ON DELETE CASCADE,
          "body" TEXT NOT NULL CHECK ("body" <> ''),
          "author" TEXT NOT NULL CHECK ("author" IN ('user', 'agent')),
          "authorSession" TEXT,
          "createdAt" TEXT NOT NULL
        ) STRICT
        """
      )
      .execute(db)
      try #sql(#"CREATE INDEX "replies_comment" ON "replies" ("commentID")"#).execute(db)

      try #sql("PRAGMA user_version = 1").execute(db)
    }
    return migrator
  }
}

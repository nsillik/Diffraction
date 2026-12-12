import Foundation
import SQLiteData

/// The database schema and its migrations. Only the app runs them (see docs/tech-stack.md, "Cross-process
/// changes").
///
/// Every migration ends by setting `PRAGMA user_version` to its number, so any process can check the schema
/// in one statement. Migrations that may have reached a user's database are never edited.
enum Schema {
  /// The schema this build reads and writes.
  static let version = 13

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

    // Milestone 3: the agent session a review is pushed to, and how each round was delivered (see
    // docs/agentic-features.md, "Choosing the session").
    migrator.registerMigration("2: agent sessions and delivery") { db in
      try #sql(
        """
        CREATE TABLE "agentSessions" (
          "id" TEXT PRIMARY KEY NOT NULL CHECK ("id" <> ''),
          "socketPath" TEXT,
          "configDirectory" TEXT,
          "seenAt" TEXT NOT NULL
        ) STRICT
        """
      )
      .execute(db)
      // The session the review is tied to, and why: the session that launched the window, the first that read
      // the review, or the user's choice. A user's choice with no session means "copy the prompt".
      try #sql(#"ALTER TABLE "reviews" ADD COLUMN "agentSession" TEXT"#).execute(db)
      try #sql(
        #"ALTER TABLE "reviews" ADD COLUMN "agentTie" TEXT CHECK ("agentTie" IN ('launch', 'reader', 'user'))"#
      )
      .execute(db)
      try #sql(
        #"ALTER TABLE "rounds" ADD COLUMN "delivery" TEXT CHECK ("delivery" IN ('pushed', 'copied'))"#
      )
      .execute(db)
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "deliveredTo" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 2").execute(db)
    }

    // Milestone 3: what each round recorded beside its snapshot tree (see docs/agentic-features.md,
    // "Consistency").
    migrator.registerMigration("3: round snapshots") { db in
      try #sql(
        #"ALTER TABLE "rounds" ADD COLUMN "agentBusy" INTEGER CHECK ("agentBusy" IN (0, 1))"#
      )
      .execute(db)
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "contentNotKept" TEXT NOT NULL DEFAULT '[]'"#).execute(db)
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "changedAfterViewing" TEXT NOT NULL DEFAULT '[]'"#).execute(db)
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "snapshotProblem" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 3").execute(db)
    }

    // A rescan from the file watcher names no paths, so a round records that files may have changed unseen.
    migrator.registerMigration("4: unseen rescans") { db in
      try #sql(
        #"ALTER TABLE "rounds" ADD COLUMN "changedAfterViewingUnknown" INTEGER NOT NULL DEFAULT 0 CHECK ("changedAfterViewingUnknown" IN (0, 1))"#
      )
      .execute(db)
      try #sql("PRAGMA user_version = 4").execute(db)
    }
    migrator.registerMigration("5: viewed files") { db in
      // A file the reader marked viewed, in one comparison of one worktree, with the version they saw. The
      // mark shows only while the file is still at that version.
      try #sql(
        """
        CREATE TABLE "viewedFiles" (
          "commonDirectory" TEXT NOT NULL,
          "worktree" TEXT NOT NULL,
          "comparison" TEXT NOT NULL,
          "path" TEXT NOT NULL,
          "version" TEXT NOT NULL,
          "viewedAt" TEXT NOT NULL,
          PRIMARY KEY ("commonDirectory", "worktree", "comparison", "path")
        ) STRICT
        """
      )
      .execute(db)
      try #sql("PRAGMA user_version = 5").execute(db)
    }
    // A round the user closed by approving the changes, with no further changes requested.
    migrator.registerMigration("6: approvals") { db in
      try #sql(
        #"ALTER TABLE "rounds" ADD COLUMN "approved" INTEGER NOT NULL DEFAULT 0 CHECK ("approved" IN (0, 1))"#
      )
      .execute(db)
      try #sql("PRAGMA user_version = 6").execute(db)
    }
    // A reply or reopen on a sent thread since the latest round, which the next round sends (issue #46).
    migrator.registerMigration("7: unsent follow-ups") { db in
      try #sql(
        #"ALTER TABLE "comments" ADD COLUMN "hasUnsentFollowUp" INTEGER NOT NULL DEFAULT 0 CHECK ("hasUnsentFollowUp" IN (0, 1))"#
      )
      .execute(db)
      try #sql("PRAGMA user_version = 7").execute(db)
    }
    // A round the user closed by marking the code reviewed, which tells the agent nothing (issue #63).
    migrator.registerMigration("8: checkpoints") { db in
      try #sql(
        #"ALTER TABLE "rounds" ADD COLUMN "checkpoint" INTEGER NOT NULL DEFAULT 0 CHECK ("checkpoint" IN (0, 1))"#
      )
      .execute(db)
      // The review's comments as they were when it was marked, so it can be undone only until they change.
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "checkpointState" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 8").execute(db)
    }
    // Whether the review's window last showed the changes since its latest round, so the next one does (issue #56).
    migrator.registerMigration("9: changes since, remembered") { db in
      try #sql(
        #"ALTER TABLE "reviews" ADD COLUMN "showsChangesSince" INTEGER NOT NULL DEFAULT 0 CHECK ("showsChangesSince" IN (0, 1))"#
      )
      .execute(db)
      try #sql("PRAGMA user_version = 9").execute(db)
    }
    // The review's base when each round closed, since a rebase can move it (issue #60). Older rounds were all on
    // the review's base, which is filled in when it first moves.
    migrator.registerMigration("10: round bases") { db in
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "base" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 10").execute(db)
    }
    // When each thread's status last changed, so the inspector lists the latest activity first (issue #73).
    migrator.registerMigration("11: status changes") { db in
      try #sql(#"ALTER TABLE "comments" ADD COLUMN "statusChangedAt" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 11").execute(db)
    }
    // The agent each session runs, now that Codex sessions are reached too (issue #87). Every session recorded
    // before was Claude Code's.
    migrator.registerMigration("12: session agents") { db in
      try #sql(
        #"ALTER TABLE "agentSessions" ADD COLUMN "agent" TEXT NOT NULL DEFAULT 'claude' CHECK ("agent" IN ('claude', 'codex'))"#
      )
      .execute(db)
      try #sql("PRAGMA user_version = 12").execute(db)
    }
    migrator.registerMigration("13: approved revision endpoints") { db in
      try #sql(#"ALTER TABLE "rounds" ADD COLUMN "approvedCommit" TEXT"#).execute(db)
      try #sql("PRAGMA user_version = 13").execute(db)
    }
    return migrator
  }
}

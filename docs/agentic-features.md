# Agentic Features

The review flow mirrors a GitHub PR review.
You leave comments on a diff, then send them to an agent as one batch.
Claude Code is the first target, and the design must work for other agents.

## The loop

1. You comment on the diff. Comments stay in a draft review.
2. You choose "Send to agent".
3. The agent reads the review, makes changes, replies per thread, and marks comments addressed.
4. The diff refreshes. You see the replies and what changed since you sent the review.
5. You resolve threads, reopen them with a follow-up, or send another round.
6. When nothing is left to ask for, you approve the changes, which closes the round and tells the agent (see [Approving](#approving)).

## Review model

- **A review pins its base.** Starting a review records the base commit, and the review always shows that base against the current code.
- **The agent committing changes nothing.** A working-tree review shows the pinned base against the current working tree, wherever HEAD has moved.
- **A pinned review follows its branch onto newer upstream commits.** When the agent rebases onto `main`, or merges it, a working-tree or staged review moves its base too, so it shows the agent's changes and not the upstream's (see [After a rebase](#after-a-rebase), issue #60). A branch or PR review keeps the base it started with.
- **A review is a sequence of rounds.** Each "Send to agent" closes a round and records the state of the code.
- **There is one draft per comparison.** Opening the same comparison in another window shows the same draft.
- **A review stores its comparison twice.** It keeps the symbolic spec, such as `main...feature`, and the resolved base and head for each round.

## Comments

- Comments and replies are Markdown, rendered in the thread (see [Markdown](#markdown)).
- A comment anchors to a line or line range on either side of the diff.
- File-level and review-level comments are supported.
- The agent can start a thread, reply, and mark a comment addressed.
- Only the user resolves a thread.
- Threads appear inline in the diff and in a trailing inspector that lists them with their status.

### Markdown

The user decided on 2026-11-15 that comments render Markdown in v1, because agents write a lot of it.

- Supported: paragraphs, emphasis, strong, strikethrough, inline code, fenced code blocks in a monospaced font, lists and task lists, block quotes, headings, tables, and links.
- A single newline breaks the line, as in GitHub comments, rather than joining lines as CommonMark does.
- Code blocks are not syntax coloured yet. They have a tinted background and a hairline border.
- Inline code is drawn as on GitHub: monospaced, on a faint, rounded tint with a little space on either side (issue #45). The tint is the quaternary label colour, so it reads in light and dark. The space and the corners scale with the comment text size. It shows in threads in the diff, threads opened in the inspector, and the inspector's one-line preview of each comment.
- A `TextRenderer` draws the tint behind each code run, and the space is kerning, so the message stays one `Text`. It wraps as before, a code run that wraps is tinted on each line, and selecting and copying give exactly the characters typed. Code that starts a line is tinted from the text's edge.
- Each code run is a `Text` of its own, joined in halves so they nest about log₂ n deep. Text with more than 200 code runs draws them monospaced without the tint, so untrusted text cannot overflow the main thread's stack: a reply of 2,000 spans, joined one inside the next, did. A test lays out the most the parser's limits allow, 64,000 spans in 256 KB, on the main thread.
- The inspector's one-line preview keeps its code, and its links are text, so a click on the row selects the thread.

Comment text is untrusted, because agents write it.

- Nothing is rendered as HTML. HTML blocks and inline HTML show as their source text.
- Nothing is loaded from the network. An image shows its description and address as text.
- A link shows its address after its text, unless the text is the address, so a link cannot pass for another.
- Only `http` and `https` links with a host open on click, in the default browser. Other links are text.
- Nesting deeper than eight blocks is flattened to text.
- The parser converts nested nodes recursively, so untrusted nesting could overflow a stack. Two limits stop that.
  - Text over 256 KB, a line with more than 32 quote or list markers, or more than 2,000 inline openers (`*`, `_`, `~`, `[`) anywhere in it, is shown as plain text, unparsed. Openers inside code count too, because a line that only looks like a fence must not hide nesting.
  - Parsing runs on its own thread with a 64 MB stack, never on the main thread. The deepest nesting the limits allow parses there, and 2,000 nested levels had overflowed the main thread's 8 MB.
- A link's address has invisible direction controls, such as U+202E, written out, so it reads in the order of its characters.
- Each message is parsed once and cached, at most 512 messages, so typing in a thread parses nothing again. Until it is parsed, a message shows as plain text.

The parser is Apple's [swift-markdown](https://github.com/swiftlang/swift-markdown) 0.9.0, over swift-cmark.

- It gives a full CommonMark and GitHub-flavoured syntax tree, with tables, strikethrough, and task lists, so the renderer decides what each node becomes.
- Foundation's `AttributedString(markdown:)` was set aside. It is good for inline styles, but block structure comes back as presentation intents that are awkward to lay out, and it has no tables.
- A Markdown view package was set aside, because each one loads images and decides link handling for us.
- swift-markdown is maintained in the Swift project, and its C core is the same cmark-gfm that GitHub uses.

The renderer is `MarkdownContent`, in `Sources/ReviewUI/Markdown`, and its tests cover each rule above.

### Starting a comment

See [user experience](ux.md#adding-a-comment) for the ways to start one.

- A new comment opens a composer in place: below its last line, below its file's header, or above the first file for the review.
- Starting a comment where a composer is already open scrolls to that composer instead of opening a second.
- Saving writes the comment as a draft. The composer stays until the saved thread is there to replace it.
- A line comment keeps the text the composer opened on, with the composer's line numbers, even if the agent edits the file before it is saved. Text that had not loaded yet is loaded as the document of that moment showed it. Re-anchoring then places it in the current code.
- Escape closes a composer and keeps its text for that target until the app quits, so starting the same comment again brings it back. Cancel discards it.
- Escape in a reply field keeps the reply and returns the keys to the diff. Cancel discards it.
- Drafts live in the database, so they survive a relaunch, and a window opened later shows them.
- The first comment on a comparison starts its review, pinning the base the diff shows.

### Threads

- A thread shows its id, where it points, a Draft badge until it is sent, and its status as a word and a colour.
- Resolve and Reopen are in the thread's header. A resolved thread collapses, and reopening expands it.
- The user can reply to a thread once it is sent. Replies take effect at once.
- The user's reply to an addressed or resolved thread reopens it, as on GitHub, so Send to Agent turns on and the next prompt counts it (issue #36).
- A reply in a sent thread, Reopen, or an edit of a sent comment is a follow-up. The comment's `hasUnsentFollowUp` records it until the next round, which sends it as it sends drafts (issue #46).
- The user can edit their own comment and delete a thread from the thread's menu. Deleting asks first, because it also deletes the replies.
- A thread updates in place when an agent replies from another process. What the user is typing in it is kept.

### Anchoring

Each comment stores the file path, side, line range, and the quoted lines.
Each comment also records the file content it was written against, captured when the comment is created and stored as a blob id in the app's object store.
A comment drafted before the agent edits the file therefore still knows what it referred to.
The quoted lines are kept for the inspector and the agent prompt.

### Re-anchoring

A spike on 2026-11-15 defined and tested these rules (see `nsillik-tmp/spikes/row-identity/FINDINGS.md`).
Re-anchoring always starts from the comment's stored file version, so a comment outdated by a temporary deletion returns when the code returns.
The rules apply in order, and the first match wins.

| # | Condition | Status | Where the comment sits |
|---|---|---|---|
| 1 | Every line survives, ignoring whitespace | Current | The same lines, wherever they moved |
| 2 | The exact block appears elsewhere in the same file | Moved | That block |
| 3 | At least one distinctive line survives | Changed | From the first to the last surviving line |
| 4 | All lines were replaced in place by similar lines | Changed | The best-matching replacement lines |
| 5 | The exact block appears in exactly one other changed file | Moved | That block |
| 6 | Otherwise | Outdated | The inspector only, with its quoted lines |

- A moved or changed comment always shows its status, so no anchor changes silently.
- Code that is moved and also edited goes outdated. A wrong anchor is worse than an outdated comment.
- An open composer is never removed by a refresh. If its comment goes outdated, it stays at the deletion site, marked outdated, with its focus and draft.
- A comment follows its file through a rename.
- A file comment has no lines to place. It is outdated while its file is not in the diff (issue #77).

#### How milestone 2 builds it

Milestone 2 applies rules 1, 2, 3, and 6, in `Reanchoring` in `Sources/ReviewStore/Anchoring`. Milestone 3 adds rules 4 and 5 before rule 6 (see below).

- Rule 0 comes first: a version with the same blob id keeps the same lines.
- Rule 1 needs every line to survive, exactly or ignoring whitespace. Lines that survive but now lie apart are moved if the exact block is found once elsewhere, and changed otherwise, spanning the survivors.
- Rule 2 needs the block to have at least 20 identifier characters and to be unique in the stored version, and it must appear exactly once in the current one.
- Rule 3 needs one surviving line with at least 3 identifier characters that is unique in the stored version. The comment then spans every surviving line of its range.
- Identifier characters are letters, digits, and underscores, as git blame counts them.
- The window works anchors out off the main actor, whenever its threads or its document change, and caches each by stored version, range, and current blob. It reads each stored version from the review's object folder once.
- Comments written against the same version of a file side share one line map, and the counts the rules need are built once per version.
- A running pass is never cancelled. Changes that arrive meanwhile run one more pass when it finishes, so an agent that writes continuously cannot starve it. Until that pass applies, a thread can sit one refresh behind for a moment.
- A line comment sits below the last line of its anchor. A thread whose anchor is not current shows Moved, Changed, or Outdated beside its status.
- An outdated thread leaves the diff and stays in the inspector, where opening it shows the lines it was written on and the whole thread.
- An open composer follows its lines the same way. If they go, it stays where they were, marked Outdated, with its text and focus.
- A comment whose stored version cannot be read is outdated, because it cannot be placed surely.
- Milestone 3 follows renames (see below).

#### How milestone 3 builds it

- Rule 4 needs every line of the range to have been removed in place, with the replacement at most 4 × lines + 8 lines long. Each significant line of the range takes its best Dice bigram similarity, ignoring whitespace, to a replacement line. The mean must be at least 0.5, and the comment spans the replacement lines that matched at 0.5 or more.
- Rule 5 needs a block of at least 40 identifier characters, as `git blame -C` does. It must appear exactly once, ignoring whitespace, in exactly one other changed file on the comment's side, and not in that file's base. A second file, a second copy, or a copy already in the base finds nothing.
- Rule 5 searches the other changed files' new sides, so the window reads them only when an outdated new-side comment carries enough to be followed, and never caches that outcome. Old-side comments sit on the pinned base, which moves only after a rebase onto newer upstream commits, when they re-anchor against the new base (see [After a rebase](#after-a-rebase)).
- Rule 5 reads the files off the main actor, through `DiffTextReader`, never through the diff, which would keep, colour, and draw every file (issue #62). It hashes each file's lines with whitespace squeezed out, and reads in full, with its base, only a file that has every line of a block. The hashes are kept by blob for the next pass, up to 64 MB, so a pass reads only the files that changed. It reads up to 8 files at once.
- Each pass has 5 seconds. A comment it has not placed by then shows Not Placed Yet in the inspector, rather than in the diff. If the pass hashed a file or placed a comment, another follows at once and starts where it stopped; one that got nowhere waits for the next change, so a diff too large for the budget cannot loop. Rule 5 needs every file, so a search cut short places nothing.
- A comment that moved to another file sits and is described in that file, as Moved. The agent's `show_review` names the file too.
- A comment follows its file through a rename: on the new side by git's rename pairing against the base, and on the old side by the base path. A file renamed between refreshes that was not in the base is followed by rule 5, if its block is long enough.
- The app and `diffraction mcp` share `DiffDocument.fileIndex(following:side:)` and the same rules, so an agent sees the comment where the user does.

Measured on 2026-11-19 in a Debug build, a review of 1,500 changed files of 400 lines each, with a comment that needs rule 5:

| Pass | Main actor | Rule 5, off the main actor |
|---|---|---|
| Before issue #62 | 57% to 81% busy, squeezing every file on each pass. With wrapping off the window never recovered within 70 s in the review of PR 64; with it on, each file's text laid out every row again | – |
| First pass | Idle | 2.2 s, every file hashed |
| After the agent edited 400 files | Idle | 0.26 s, 400 files hashed |
| Nothing changed | Idle | 3 ms |

An opt-in test replays the spike's synthetic sets, ported with their seeds, against these rules. Set `TEST_RUNNER_DIFFRACTION_REANCHOR_CORPUS` to the spike's swift-syntax clone to run it (`ReanchoringCorpusTests`).

| Set, 600 cases each | Correct | Wrong anchor | Wrongly outdated |
|---|---|---|---|
| Development (spike: 571, 0, 29) | 572 | 0 | 28 |
| Held out (spike: 567, 0, 33) | 570 | 0 | 30 |

- Every case of moveAndEdit stays outdated, by design, as in the spike.
- The real-history set was not replayed, because it needs the spike's blind labels re-run against these rules.

#### The pinned base, as milestone 2 builds it

- A working-tree or staged window whose comparison has an open review compares against the review's base, not HEAD. Its subtitle says "against the review's base".
- The window looks the base up when it loads, and pins it as soon as its first comment starts the review. It then replaces its refresher, so every later refresh uses the pin.
- An agent's commit therefore changes nothing on screen, and its threads stay where they were.
- The base is checked on every load. A base that is gone shows an error that says so, and the comments are kept.
- Branch and pull request reviews, which compare commits, are not pinned yet.

| Test | Correct | Wrong anchor | Wrongly outdated |
|---|---|---|---|
| 600 synthetic edits, held-out set | 567 | 0 | 33 |
| 80 real cases, labelled blind by model agents | 64, plus 4 in the right place under another status | 1 | 11 |

GitHub's stricter rule, where any changed line outdates a comment, would have outdated 43 of the 80 real cases.

## Storage

- Comments never live in the repo.
- One app-owned SQLite database lives in `~/Library/Application Support/Diffraction/`.
- Reviews are keyed by the git common directory, so all worktrees of a repo share a store.
- The app, the CLI, and the MCP server all use the same database.

### Schema

The database has five tables. Milestone 2 created four, and milestone 3 added `agentSessions`. Migration 6 marks approved rounds, migration 8 marks checkpoints (issue #63), migration 9 remembers whether a review's window shows the changes since (issue #56), migration 11 records when a comment's status last changed (issue #73), and migration 12 records each session's agent (issue #87).

| Table | Holds |
|---|---|
| `reviews` | The common directory, the worktree, the comparison's symbolic spec, the pinned base, the object format, and when the review was closed, if it was. |
| `rounds` | Each send: its number, time, and HEAD, its snapshot tree, how it was delivered and to which session, which agent session picked it up and when, the labels in [Consistency](#consistency), and whether it approved the changes or is a checkpoint. |
| `comments` | A thread's first comment: scope, path, side, line range, quoted lines, file version, body, status, author, and the round it was sent in. |
| `replies` | Later messages in a thread, by the user or an agent. |
| `agentSessions` | Each agent session Diffraction has heard from, with its agent, `claude` or `codex`, and the socket and configuration folder it reported. Sessions recorded before migration 12 are Claude Code's. |

- A review also records the session it is tied to, and why: `launch`, `reader`, or `user`. A user tie with no session means "copy the prompt".

- Ids are integers that are never reused. People and agents write them as `r3` and `c12`, and a comment's id also names its thread.
- An author is the user or an agent. An agent's comments and replies record its session id when it gives one.
- The draft for a comparison is its open review in that worktree. A unique index allows only one, so two windows or processes starting it at once share it.
- Closing a review ends it as the draft. The comparison's next comment starts a new review with a new base.
- A new comment is a draft until it is sent. Sending closes a round, and the review's drafts join it.
- Agents never see drafts. To an agent, a draft's id does not exist.
- Replies and status changes take effect at once. They are not held for the next send.
- A status is open, addressed, or resolved. An agent may only mark a thread addressed, and a resolved thread stays resolved when an agent replies to it.
- The user's reply to a sent thread that is addressed or resolved reopens it in the same transaction, unless the reply sets a status itself.
- A line comment's file content is written into the review's object folder before its row, so a row never names a missing object.
- Deleting a review deletes its rows and its object folder. A closed review cannot be sent.

## Changes since my review

- Closing a round records the diff the user last saw: the pinned base plus the new-side files on screen.
- The round does not re-read the disk at send, so it cannot capture a half-written file.
- "Changes since my review" is the diff from the previous round's snapshot to the current code.
- An edit made after the user's last refresh, but before send, appears under "changes since".

### How milestone 3 builds it

The code is `ChangesSince` in `Sources/ReviewStore/Snapshots`, and `ChangesSinceModel` in the app.

- **Review › Show Changes Since Last Round** (⌥⌘R), or the toolbar's clock toggle, shows the changes since the latest round in place of the review's diff. The same command, or Show Whole Review in the banner, goes back.
- The diff on screen is snapshotted the way a send snapshots it, into the review's folder. Git then diffs the round's tree against that tree with `diff-tree`, so the changes are git's own diff, and they load, highlight, and navigate like any other.
- Git reads the review's object folders first, with the repository's objects as the last alternate. Nothing is written into the repository.
- Each comparison writes the snapshot of the code now into a scratch object folder in the temporary folder, not the review's. Git reads the scratch folder, then the review's folder, then the repository's objects (`Repository.objectDirectories`).
- A comparison's scratch folder is deleted once a newer comparison has replaced it and one more has followed, so loads still reading it can finish, and when the view closes. The review's folder never grows while the view is open.
- Scratch folders are kept under a folder for the app's process. Quitting removes it, and a launch removes the folders of processes that are gone, as after a crash (issue #27).
- A path either round could not keep, such as a binary that changed between display and Send, is not compared. The round's entry is set to the current one, so git never reads the missing object, and the banner lists the path. A collapsed untracked folder is in neither tree, and the banner lists it too.
- The comparison follows the review's diff: it runs again after each refresh and after each send, against the latest round unless the user [chose another point](#choosing-what-changes-are-counted-from). One runs at a time, and changes that arrive meanwhile run one more.
- The review remembers whether its window shows the changes since or the whole review, in the store (`reviews.showsChangesSince`, migration 9), so the next window for it opens the same way, including one `diffraction .` opens (issue #56). Every switch is remembered: the toggle, ⌥⌘R, Show Whole Review, and picking a thread in the inspector.
  - A review with no rounds has nothing to compare with, so it opens on the whole review, as before.
  - A latest round with no snapshot, or a comparison that fails when the window opens, opens on the whole review with a note above the diff saying why, and Dismiss. The choice stays remembered for when there is something to compare.
- After a rebase onto newer upstream commits, the changes since a round leave the upstream's changes out (see [After a rebase](#after-a-rebase)).
- After **Mark as Reviewed**, the latest round is the checkpoint, so the changes since start there (see [Mark as Reviewed](#mark-as-reviewed)).
- A comparison that takes longer than 20 seconds is cancelled, and the banner says so and offers Try Again beside Show Whole Review (issue #62). It does not compare again by itself until Try Again or a different point to count from. Try Again has no limit, since the reader asked for it. Comparisons after a refresh have the limit again once that run finishes. Reading the new sides, writing the snapshot's trees, and git each stop when cancelled, and going back to the whole review cancels a comparison too.
- The banner names the round and when it was sent, and adds the round's labels: the agent was working, files changed after the user last looked, and paths not compared.
- The sidebar lists the changed files. Picking a thread in the inspector goes back to the review.
- Comments go on the new side, which is the review's new side, so a comment written here is a comment on the review's diff and shows in both. A line removed since the round cannot take one, and says why (see [user experience](ux.md#comments-in-other-diffs)).
- The window's review model attaches this diff as a second one: it gets every thread and composer the review's diff gets, except line threads on the old side, and its comment requests open composers here, keeping the text they were started on from this diff.
- A round without a snapshot, sent before milestone 3 or whose snapshot failed, says there is nothing to compare.

| Check | Result |
|---|---|
| A round, then an edit to a changed file, an edit to an unchanged one, an added file removed, and a new file | Exactly those four files, with the round's version and today's loading through the review's folder |
| A binary not kept at Send | Listed as not compared, and no git error |
| `.git/objects` before and after, in tests; the whole `.git` before and after, in the real app | Unchanged |
| Real app: send, the agent edits two files, open changes since, then the agent edits a third | Two files, then three, with no reload by hand |

### Choosing what changes are counted from

The banner's title is a menu of what the changes are counted from (issue #74). **Review › Count Changes From** has the same rounds and commits, for the keyboard.

- **Rounds**, newest first, each with its kind (Sent, Approved, or Reviewed) and time. A round that did not record its diff is disabled.
- **Commits**: the 50 most recent commits reachable from HEAD since the review's base, newest first, with short id, subject, and relative time. A range lists its own head's commits. They are listed off the main actor, again after each refresh.
- **More…** takes any revision, for a commit the menu does not list.
- **Mark as Reviewed** is last in the banner's menu.

A commit's tree is compared with the code now, which is the working tree for a working-tree review. git has the commit, so it needs no snapshot.

- The choice applies to that window, and outlives a look at the whole review. A new round, from any window, goes back to the latest round. The review remembers only that the changes since show, so a relaunch opens on the latest round.
- Agents see no difference: `show_review` is unchanged.
- **After a rebase or an amend**, the commit the user chose is still what is compared, so anything the rewrite changed shows. The menu and the banner name the commit it was rewritten as, found by author, author date, and subject, or say it is not on the branch now.
- A commit without the upstream commits the branch has since moved onto is replayed onto them, as a round's snapshot is, so the upstream's changes are left out. Only commits on an upstream branch that the agent did not make, by the reflogs, count as the upstream's. A commit older than them is compared as it is.

| Check | Result |
|---|---|
| A commit, then another commit, an uncommitted edit, and an untracked file | Exactly the later three |
| A commit, then a merge of `main` | Only the agent's later changes |
| A commit that a rebase rewrote, or a squash absorbed | Only the agent's later changes |
| A commit amended with another version of a binary file, or with an added line moved | The amendment |
| `.git/objects` before and after | Unchanged |

### After a rebase

The user decided on 2026-11-19 that a review follows its branch onto newer upstream commits, that the upstream's changes are hidden with a count and a Show button, and that comments on lines only the upstream changed go outdated as usual (issue #60).

- **Detecting it:** after the window loads, and after each refresh in which HEAD moved, the window looks for the branch the base came from: `origin/HEAD`'s branch, then `origin/main`, `origin/master`, `main`, and `master`, never the branch HEAD is on. If HEAD's fork point from that branch strictly descends from the base's, the agent rebased onto newer upstream commits or merged them. A squash or reword of the agent's own commits leaves the fork point where it was, so it changes nothing.
- **The agent's own commits are never upstream.** They reach the upstream branch too, when the agent pushes to it or its branch is merged there and fetched. So the base moves only if none of the commits between the two fork points is the agent's: one its branch's reflog says was made there (`commit`, `commit (amend)`, `commit (merge)`, `cherry-pick`, `revert`), one a rebase rewrote by HEAD's reflog (`rebase (pick)`, `(reword)`, `(edit)`, `(squash)`, `(fixup)`), or one in the history of the HEAD a round was sent at. Once the agent's work is on the upstream branch, the base stays, so later upstream commits show in the review until the next base clear of it, as before issue #60. Commits a fetch, pull, merge, or rebase brought in are someone else's, and so are upstream commits made locally on another branch, which the branch's reflog does not list.
- **The new base:** a review that started on the upstream, the usual case, moves its base to the new fork point, a commit in the repository. One that started on the agent's own commits moves to those commits' changes replayed onto the new fork point, as a commit written into the review's object folder. Where those changes and the upstream's touched the same lines, the base keeps the old version of the file, so the review shows the upstream's changes there.
- The store moves `reviews.base`. Each round keeps the base its snapshot was built on (`rounds.base`, migration 10), filled in for older rounds when the base first moves.
- **Changes since a round** built on an older base replay the round's snapshot onto the base on screen, so the diff holds what the agent changed since the round and not what the upstream brought in. A file both changed in the same lines keeps the round's version, and the banner says it shows the upstream's changes too.
- The banner says the branch moved onto newer upstream commits, from which base to which, and how many files the upstream's changes touched. **Show Upstream Changes** compares from the round's own snapshot instead, and **Hide Upstream Changes** leaves them out again.
- The sidebar's footer says when the review's base moved, and to which commit.
- Comments are re-anchored as always: one on lines the upstream changed goes outdated, and an old-side comment follows the new base.
- **Nothing is written into the repository.** git's `merge-tree` and `commit-tree` would write into the review's folder, but writing an object the repository already has makes git touch the repository's copy, to keep it from being pruned. So the replay reads with `diff-tree`, `cat-file`, and `merge-file -p` on temporary files, and writes its trees and commit with the review store's own object writer, as snapshots do. The tests compare every file under `.git/objects`, with its modification time, before and after.

| Check | Result |
|---|---|
| Rebase onto `main` with no overlap, and with the agent and `main` editing one file in different places | Only the agent's changes, in the whole review and since the round; the file merges |
| `main` and the agent edited the same line | The base keeps the old version, the changes since keep the round's, and the banner names the file |
| A merge of `main` instead of a rebase | The same as a rebase |
| A squash of the agent's own commits, `main` unchanged | No move |
| The agent pushes its commit to `origin/main` and commits again | No move |
| The agent's branch merged into `origin/main` elsewhere and fetched, with or without the reflog | No move |
| `.git/objects` before and after, in tests and in the real app | Unchanged, modification times included |

### Snapshots

A spike on 2026-11-15 proved the storage design and settled these rules (see `nsillik-tmp/spikes/snapshots/FINDINGS.md`).

- Each review has its own git object directory, next to the database, under a folder for its repo.
- A review's directory holds every object its snapshots and comments need, except objects of the pinned base tree.
- The app writes snapshot objects itself, in-process, from content the diff view already holds.
- The repo's objects are only ever read, and are passed to git per command. No alternates file is written.
- No git process that writes Diffraction's objects can see the repo's objects. Otherwise git updates timestamps on the repo's own object files.
- Nothing is written into the repo, and nothing appears in `git log` or a push.
- The file content recorded for each comment is written into the same directory, for both sides.
- Deleting a review deletes its directory. Git's garbage collection never runs on it.
- Binary files are read from disk at send and kept only if they still match what was displayed. Otherwise the round records "content not kept".
- A file in Git LFS keeps its pointer as its blob, and an LFS image's content is copied beside the review's object folder by oid, so the changes since the round can show it after the store is pruned (see [tech stack](tech-stack.md#git-lfs), issue #71).

Sending costs 40 to 72 ms for 20 changed files in the spike's prototype, whatever the size of the repo.

#### How milestone 3 builds it

The code is in `Sources/ReviewStore/Snapshots`, and `WindowReviewModel` calls it at Send.

- The snapshot is the base tree with each file's new side as the diff on screen showed it. Text comes from the diff, which rebuilt it from the base and the patch, so the round holds exactly what the user read.
- A deleted file and a renamed file's old path leave the tree. A pure rename, a mode change, and a submodule borrow the object the base already has.
- A binary or oversized new side is read at Send: from disk for the working tree, otherwise from the repository. It is kept only if it still has the id the diff showed, and only up to 100 MB. Otherwise the tree keeps the shown id, and the round lists the path as content not kept.
- A collapsed untracked directory is left out of the tree, and listed the same way.
- Blobs and trees are written in process as loose objects, into the review's folder only. Only trees along changed paths are rebuilt; unchanged subtrees keep the base's ids.
- Base trees are read with one `git cat-file`, which writes nothing.
- The round's row names the tree only after its objects are written. If the snapshot fails, the round is sent without it and records why, because Send never waits or retries.
- Commit comparisons, such as a branch or a single commit, are snapshotted the same way, and the snapshot equals the commit's own tree. The changed files' blobs are copied into the review's folder, so the round does not depend on the branch surviving.

| Check | Result |
|---|---|
| Working tree with edits, a rename, deletions, a new nested folder, an untracked file and link, a mode change, and a binary file | The tree equals `git add -A` then `write-tree` in a scratch index and object folder |
| A commit's diff | The tree equals the commit's tree |
| The repository's `.git/objects` before and after a snapshot | Same files and modification times |
| The same in the real app, two sends on a 506-file clone, whole `.git` compared | Same files, sizes, and times |
| Send in the real app, 23 changed files | 18 ms for the first snapshot, 30 objects; 11 ms for the second, 3 objects |
Snapshotting the disk instead took up to 5.6 seconds on a very large repo, and failed 113 of 379 times while an agent was writing.
Disk snapshots remain the fallback where no on-screen diff exists, such as a send from the CLI.

### Consistency

- Send never waits and never retries.
- If the agent's session is busy at send, the round says: "The agent was still working when you sent this. Its later edits appear under Changes since."
- If files changed after the on-screen diff was computed, "changes since" says how many changed after the user last looked.
- The agent's busy status is used only for these labels, never to block or delay a send.
- The busy status is the target session's `status` in the listing Send already makes. A copied round has none.
- The live refresher keeps the working-tree paths of changes that no document on screen covers yet: those waiting for a job, and those a running job covers. The round stores them. Git's own files, such as the index, do not count.
- A rescan from the watcher, as after dropped events or a backlog over 5,000 paths, names no paths. The round then records that files may have changed unseen, and says so.
- A binary new side is written into the review's folder as soon as it is read at Send, so a send holds one at a time.
- The inspector lists the rounds, newest first, with their new comments, how each was delivered, who picked it up and when, and these labels. The footer adds the busy label to the send's confirmation.

### When the repo changes underneath

- Only the loss of the pinned base's objects breaks a review. Repo garbage collection, repacking, amending, and re-cloning with the base present all left snapshots intact.
- If the base disappears, the review keeps its comments, and both its diff and "changes since" are unavailable until it is re-pinned.
- Every such failure in the spike was a loud git error that named the missing object, never a silently wrong diff.
- A review whose repo has moved is detected, and relinking it is not yet designed.

## Agent interface

The MCP server and the CLI offer the same operations.

| MCP tool | CLI command | Purpose |
|---|---|---|
| `show_review` | `diffraction review show [id]` | Read a whole review with every thread and its code context. |
| `show_thread` | `diffraction thread show <comment>` | Read one thread, for a follow-up on a single comment. |
| `create_comment` | `diffraction comment [--review r2] [--file path [--line n [--end-line n] [--side old\|new]]] <text>` | Start a thread for the user. |
| `reply` | `diffraction reply <comment> [--addressed] <text>` | Reply to a thread, optionally marking it addressed. |
| `mark_addressed` | `diffraction addressed <comment>...` | Mark several comments addressed without a reply. |
| None | `diffraction review list` | List reviews, for people and scripts. |

### Starting a thread as an agent

Open Diffraction once to initialize the local store. From a Git worktree, an agent can leave a note before the user has sent anything.

```sh
diffraction comment "I left the existing fallback in place. Should it also apply to guests?"
diffraction comment --file Cart.swift --line 5 --end-line 6 "Is this the right rounding rule?"
diffraction comment --review r2 --file Cart.swift --side old --line 6 "This was the previous default."
```

The MCP equivalent of the second command is `create_comment` with `{"path":"Cart.swift","line":5,"end_line":6,"body":"Is this the right rounding rule?"}`. The tool and CLI return the review and comment IDs. The CLI accepts `--json` and reads Markdown from stdin when the text is `-`.

Omit the review ID to start or join the working-tree review in the process’s current repository. Specify `review_id` (CLI `--review`) for another open comparison, including staged changes and commit ranges. Omit the path for a review note. A path alone comments on the whole file. Use the repository-relative display path in the diff, including the destination name for renames. Lines are 1-based and inclusive, defaulting to the new side.

The inspector labels these threads **Agent**. They are visible immediately, without sending drafts, acknowledging a round, or creating a checkpoint. Reply and choose **Send to Agent** to ask for follow-up, or resolve the thread. Reports include the original `author`. New agent threads have report status `awaiting_user` and stay out of the agent’s open tasks. Read them by ID, even before the first send.

### Reading and answering threads

- `show_review` with no id returns the newest review with open comments on the current worktree.
- After **Mark as Reviewed**, `show_review` and `diffraction review show` add "Round 3 · Checkpoint: the user reviewed up to here and asked for nothing", and the JSON has `checkpoint_round`, until the next round is sent. Its `round` is the latest round that was sent, which is the one the agent picks up. The tool's description says what a checkpoint means (issue #63).
- Reading a review, or one of its threads, marks it "picked up" and records the agent's session id. An approval's note points the agent at one thread, so reading that thread counts.
- Each thread says who wrote its latest message, as `latest_from`. When the user replied last, `show_review` and `show_thread` say so above the comment and label that reply "latest", so the agent answers it rather than the first comment.
- An approved review says so, as `approved_round`, and tells the agent there is nothing to do when no comment is open.
- One id names a comment and its thread.
- Each thread carries its file, side, line range, the opening comment, the quoted lines, the surrounding diff, and whether that code has changed since.
- `reply` and `mark_addressed` return the comments that are still open, which the agent uses to track progress.
- A mistake the agent can fix, such as an unknown comment id, returns a tool error that names the next step.
- Results are markdown only. Claude Code shows the model structured JSON in place of the text when a result has both, and the JSON is twice the size.
- The CLI offers the same content, with `--json` for scripts.

- **MCP is the primary interface for Claude Code.** The prompt sent to the agent names the MCP tools first.
- **The CLI serves other agents and the user.** Any agent that can run shell commands can use it.
- **MCP is the primary interface for Codex too.** Codex's sandbox cannot write the review store, and MCP servers run outside it.
- **Setup commands configure Claude Code and Codex.** They register the MCP server and allow the review commands, so nobody edits settings by hand.
- **The CLI fails helpfully.** If it cannot write the database, it prints what to change.

### How milestone 2 builds it

The code is in `Sources/AgentInterface`, which only the CLI links.

- `AgentReviews` serves the MCP tools and the CLI alike. The tools return its reports as markdown, and the CLI prints the same markdown, or JSON with `--json`.
- A thread's code context is the diff the app would show: the comparison resolved again in the review's worktree, against the review's pinned base. New working-tree sides are rebuilt from the base and the patch.
- Each line comment is re-anchored from its stored version, with the app's rules. `code_now` is `unchanged`, `moved`, `changed`, `outdated`, `file_gone`, or `unknown` when the code cannot be read. Unchanged code that edits have pushed elsewhere says where it is now.
- The diff context is the file's rows from three before the commented lines to three after, as a unified diff. Each run of changes lists its removed lines, then its added ones. The commented lines carry ▶.
- An outdated comment shows its quoted lines, numbered from where they were.
- Without an id, `show_review` takes the newest review with open sent comments in the agent's own worktree, and nowhere else. A sibling worktree's review belongs to another agent, so the error lists it and says to pass its id only if the user asked.
- Reading a review records the round as picked up, with `CLAUDE_CODE_SESSION_ID`, which Claude Code passes to its MCP servers and its shell commands. The first reader of a round is kept.
- A comment or reply is at most 256 KB, the most the thread view parses as Markdown. The CLI reads standard input only that far.
- A comment id can be given as text, such as "c3", or as a number. A malformed one is named in the error.
- Replies and status changes are one transaction each. The store's change signal makes them appear in an open window at once.
- An agent may only mark a comment addressed. A reply with `addressed: true` marks it in the same transaction.
- A mistake the agent can fix, such as an unknown or draft comment id, a malformed id, or an empty body, is a tool error that names the next step.
- If the database cannot be opened for writing, the error says to use the MCP tools, which run outside Claude Code's sandbox, or to allow the folder in the sandbox settings. This message was not tested under a real Claude Code sandbox.
- Under Codex's sandbox the database opens but refuses writes, and the handoff file cannot be written. Both errors say to use the MCP tools or run `diffraction setup codex`. This was run with `codex sandbox -P :workspace` on Codex 0.174.0 on 2026-12-06.
- Codex gives its MCP servers only a few basic variables, such as `HOME` and `PATH`, and no `CODEX_*` ones, and its `initialize` names no thread. Each `tools/call` names the thread in its `_meta`, as `threadId`, next to `x-codex-turn-metadata`, so the server records that thread as the reader and the replies' author. A call with `threadId` but no `x-codex-turn-metadata` is not trusted as Codex's. Verified on Codex 0.174.0 on 2026-12-06.
- The thread's `CODEX_HOME` comes from its session file, `rollout-<time>-<thread id>.jsonl`, which the server's parent, the background server or the session's own process, holds open. A home that is not the default is recorded with the session, so later sends ask that home's background server.
- Without a thread in the call, the server falls back to its parent process: the one CLI session file the parent holds open. A server started by the background server has the server as its parent, which holds no CLI session file, so it finds none rather than guessing, and the reply is recorded without a session.
- `show_review` and `show_thread` declare `anthropic/maxResultSizeChars` of 200,000, so Claude Code passes a large review to the model rather than saving it to a file.
- The CLI's replies are written as the agent, with its session id when one is set. People reply in the app.

Real Claude Code sessions handled a four-comment review with no further prompting, on Claude Code 2.1.325 with Haiku, in a throwaway repository. The comments were a rename, a division by zero, a question that said not to change the code, and a review-level request for a README line.

| Run | Interface | Replies | Addressed | Code |
|---|---|---|---|---|
| `claude -p`, MCP server from `--mcp-config` | MCP tools | 4 of 4 | 3, and the question left open | Tests by hand pass |
| `claude -p`, no MCP server, `Bash(diffraction:*)` allowed | CLI | 4 of 4 | 3, and the question left open | Tests by hand pass |

- Both runs left the question's code alone and answered it with `addressed: false`.
- The MCP run recorded the session that picked the round up.
- A CLI reply appeared at once in an open app window, rendered as Markdown and marked Addressed.

MCP is preferred for two reasons.

- Each CLI call from Claude Code raises a permission prompt unless it is allow-listed, and the user is looking at Diffraction, not the terminal.
- Under Claude Code's optional sandbox, shell commands cannot write outside the working directory, so the CLI cannot reach the database. MCP servers run outside the sandbox.

## The prompt

"Send to agent" delivers this prompt, by live push or by clipboard.

```text
This is the user's code review from Diffraction, their diff review app. It is not from another Claude session.

Review r1 has 6 open comments on your changes in this worktree. Read it with the diffraction MCP tool show_review (review_id "r1"). For each open comment, make the change it asks for, then call reply with the comment id, a one-line summary, and addressed: true. If you disagree or need an answer, reply with addressed: false and leave the code as it is.

If the diffraction tools are not available, use the CLI: `diffraction review show r1`, then `diffraction reply <comment-id> --addressed "<summary>"`.
```

- The first send after **Mark as Reviewed** adds a paragraph after the first sentence: "The user had already reviewed the code as it was at round 3, and marked it reviewed without sending anything, so new comments are about what changed after it." It names the latest checkpoint since the last send, and Send Again repeats it with its round (issue #63).
- The first sentence counters Claude Code's framing of a pushed message as coming from another session.
- A prompt pushed to Codex leaves out "It is not from another Claude session.", because Codex shows a queued message as the user's own. A copied prompt keeps it, since the agent it is pasted into is not known, and the Claude Code wording is the one verified (issue #87).
- In three live runs on Haiku, the agent handled all six test comments with no further prompting.
- On a comment that asked a question, every run left the code alone and replied without marking it addressed.

The spike ran one session per variant, on Haiku only, and did not test a second round or large reviews.

## Delivery targets

| Order | Target | How it works | Status |
|---|---|---|---|
| 1 | Copy as prompt | "Send" copies a short prompt that points the agent at the review. | v1, and the fallback for every other target |
| 2 | Live push | The app writes the prompt to a running Claude Code session's inbox socket, or puts it on a Codex TUI session's queue. | v1, verified by spike on Claude Code v2.1.325, and on Codex 0.174.0 (issue #87) |
| 3 | Embedded agent | The app hosts an agent session through Agent Client Protocol. | Future |

The comment store and CLI are the same for all three targets.

### Copy as prompt, as milestone 2 builds it

- **Send to Agent** is the toolbar's prominent button and the Review menu's item (⌥⌘S). It shows while the review has a draft or an open thread. With neither, it becomes **Approve** (see [Approving](#approving)).
- It is enabled only when there is something the agent has not been sent: a draft, or a reply or reopen in a sent thread since the latest round (issue #46). After a send, the open threads are the agent's to work on, so the button stays Send to Agent but disabled, without its tint. Its help and the inspector's summary say the review was sent and is waiting for the agent. When the agent has addressed every thread, it becomes Approve.
- An open thread whose latest message is the agent's, such as a question it replied with `addressed: false`, is the user's turn. When every open sent thread is like that, nothing says "waiting for the agent". The summary says "the agent answered c1", and the help says "The agent replied in c1 and left it open. Reply to send more, or resolve it."
- **Review › Send Again**, in the menu only, delivers the latest round's prompt again, pushed or copied as Send does, without a new round. It is enabled while sent threads are open and nothing new is drafted, such as when the agent missed a push or its session was restarted. The round records how it was delivered this time, and the footer says "Round 2 sent again to …", even when the round was picked up before, since a round keeps its first pickup. An approval whose note is still open repeats the approval's message.
- Sending closes a round in one transaction: it records the time and HEAD, and the draft comments join it. HEAD is read at send, since the agent may have committed since the window loaded. Milestone 3 adds the round's snapshot (see [Snapshots](#snapshots)).
- While a send is in flight the button is disabled, so a double press cannot make an empty second round.
- Typed comments that are not saved are not drafts, so a send would leave them out. Every send and approval asks first: the toolbar's button, ⌥⌘S, Send Again, Approve With Note, and Approve Without Notifying (issue #61).
  - Mark as Reviewed asks too, with **Mark Anyway** (issue #63).
  - Unsaved means a new comment's composer with text, text in the inspector's note field, a reply with text, an edit whose text differs from the comment, or text kept from a composer closed with Escape. Those of other windows on the same review count too.
  - A sheet on the window says how many and where, one a line, such as "A reply in c4" and "A new comment on Foo.swift, line 12". It offers **Send Anyway** (or **Approve Anyway**) and **Cancel**, the default, so Return and Escape never send.
  - Going ahead keeps their text where it is. Cancel scrolls to the first and puts the keys in it, and a closed comment's composer opens again with its text.
  - Empty composers and unchanged edits do not count, so most sends ask nothing.
  - Closing a window that holds unsaved comments asks too, with **Close Anyway**, which discards their text (issue #76).
- The prompt above is then copied, with the review's id and its number of open sent comments. `AgentPrompt` in the review store builds it.
- The sidebar's footer says which round was sent and that the prompt is on the clipboard.
- In a real run, Haiku given the copied prompt read the review over MCP, made the change, and replied, with no further prompting.

### Approving

The user decided on 2026-11-17 that Approve tells the agent by default, and that a user's reply reopens a thread (issues #36 and #37).

- When the review has no draft and no open thread, the toolbar's Send to Agent becomes **Approve**, in the same place. ⌥⌘S does whichever the toolbar shows.
- Approve closes a round that asks for nothing more. The round records its snapshot of the diff on screen, as a send does, so "changes since" starts from what was approved. Threads the agent addressed are resolved.
- It tells the agent as Send does: it pushes to the review's session, or copies the message. **Review › Approve Without Notifying** only records the round.
- Draft review comments go with the approval as its notes. One note is named with `show_thread`; several are named together, with `show_review`. The toolbar then shows Send to Agent, since the note is feedback too, and **Review › Approve With Note** approves instead. A draft on a line or file is feedback to send, so it rules Approve out, as an open thread does.
- With no review yet, Approve starts one, pinning the base on screen, as a first comment does. It needs a diff with changes then. A started review can be approved with no changes left, such as after the agent reverts what was asked, since the user is the judge.
- The round is marked approved in the store. An approval stands until the next round, or until the user reopens a thread by replying: one from before it, or a note the agent had answered. Its own notes are open by design, and do not end it while unanswered. `show_review` reports `approved_round` only while it stands. `show_review`, `diffraction review show`, and `diffraction review list` say the review is approved.
- The inspector's round history labels the round Approved, says "No changes requested" or "With a note", and says "Agent not told" when it was only recorded. The inspector's summary adds "approved in round N".

The message Approve sends:

```text
This is the user's code review from Diffraction, their diff review app. It is not from another Claude session.

The user reviewed the working-tree changes shown at approval time, and approved them in review r1, with no further changes requested. There is nothing to do for this review.
```

- For Staged Changes it names only the staged changes shown at approval time. Both prompts keep that scope on Send Again. The round still records send-time HEAD for base checks, since HEAD can move while the user chooses a session.
- For a commit or range it names the resolved commit on the new side of the displayed diff. Migration 13 stores that commit separately from checkout HEAD so Send Again can name it even after a branch moves. Older approvals omit the commit when sent again.
- With a note, the last sentence is replaced: "They left one note, c2. Read it with the diffraction MCP tool show_thread (comment_id "c2"), do what it says, then reply to it with addressed: true. If the tools are not available, use `diffraction thread show c2`."
- With several notes: "They left notes, c2 and c3. Read them with the diffraction MCP tool show_review (review_id "r1"), do what they say, then reply to each with addressed: true. If the tools are not available, use `diffraction review show r1`."

A real Claude Code 2.1.326 session on Haiku ran the whole loop on 2026-11-17, in a throwaway repository, with every push to its own socket.

### Mark as Reviewed

The user decided on 2026-11-19 how to follow changes from a point without telling the agent, such as after reviewing code someone else already reviewed (issue #63).

- **Mark as Reviewed** closes a round of its own kind, a checkpoint, with the snapshot of the diff on screen, as Send and Approve do. Nothing is pushed or copied, and it is not an approval.
- It is in the ▾ beside the toolbar's Send to Agent or Approve, and in the Review menu (⌥⌘K). The ▾ also holds the actions that were only in the menu: Send Again, Approve With Note, and Approve Without Notifying. It works whatever the button says, and while Send waits for the agent.
- Changes since start from the checkpoint. In Changes Since, which shows at once, the diff is empty until the agent edits again; the banner says "marked reviewed at" in place of "sent at".
- Open threads stay open and drafts stay drafts, with no comment joining the round, so the next send takes them. A reply waiting to be sent still waits. It starts a review if the comparison has none, as Approve does.
- It is not sent, so the agent's turn is unchanged: "waiting for the agent", Send Again, the delivery state, and pickup all follow the latest round that was sent.
- The inspector's round history shows "Round 3, Checkpoint" with "Checkpoint: you reviewed up to here and asked for nothing". The footer says "Round 3 marked as reviewed. Nothing was sent, and changes since start here", with Undo.
- **Undo**, in the footer, the ▾, and the Review menu, takes the checkpoint back while it is the latest round and the review's comments are as they were: no comment, reply, edit, status change, or deletion since, by the user or the agent. The checkpoint keeps a fingerprint of the review's threads (`checkpointState`), which the store and the window compare, so a relaunch in between changes nothing. The snapshot's objects stay in the review's folder, unreferenced.
- Undoing a checkpoint that started the review, with no comment and no other round, removes the review, so the window follows HEAD again as before.
- Unsaved comments warn first, with **Mark Anyway** (issue #61). Comments on code before a checkpoint are not supported.

| Step | Result |
|---|---|
| Round 1: a comment on a changed line | Read with `show_review`, answered, and marked addressed |
| The user replied in the addressed thread | The thread reopened, Send turned on, and round 2's prompt counted 1 open comment |
| Round 2 | The agent answered the user's latest reply, reverted the line as asked, and marked it addressed again, 6 seconds after the push |
| Approve, no note | The agent said the review was approved and did nothing, and called no tool |
| Approve with a note asking for a comment line | The agent read the note with `show_thread`, added the line, and replied with addressed: true |

### Setting up Claude Code

`diffraction setup claude` registers the MCP server for all the user's projects and adds the allow-list entries.

- It shows what it will change first, and changes nothing that is already right, so running it again is harmless.
- `--dry-run` only shows. Without `--yes`, it asks in a terminal and refuses elsewhere, so an agent cannot change the user's settings without the user.
- The server is registered with `claude mcp add --scope user`, because Claude Code owns `~/.claude.json`. A registration with another command, such as an older app's, is removed and added again.
- The server runs `~/.local/bin/diffraction mcp` when that link points at the running CLI, because the link follows the app through updates. Otherwise it runs the CLI's own path.
- The allow-list entries are the five MCP tools and `Bash(diffraction review:*)`, `Bash(diffraction thread:*)`, `Bash(diffraction comment:*)`, `Bash(diffraction reply:*)`, and `Bash(diffraction addressed:*)`.
- They are inserted into the settings file's own text, after its existing entries and in its layout. Every other byte stays as the user wrote it: key order, indentation, and numbers such as `0.1`. The result is parsed and checked before it is written.
- A settings file that is a link, as from a dotfiles repository, is followed: the file it points to is edited in place, keeps its mode, and stays linked.
- Before each change, a copy of the file as it was is written beside the settings path as `settings.json.before-diffraction`, with the same mode.
- A `permissions` that is not an object, or an `allow` that is not a list, is refused with a message. Unexpected values inside `allow` are kept.
- Claude Code keeps both files in `CLAUDE_CONFIG_DIR` when it is set, so setup reads and writes there too, and `claude mcp add` inherits it.
- `HOME` and `CLAUDE_CONFIG_DIR` decide whose configuration changes. Development and tests always point them at temporary folders.
- Running Claude Code sessions must be restarted to load the server.

### Setting up Codex

`diffraction setup codex` registers the MCP server for all the user's projects, and lets the review commands run outside Codex's sandbox.

- It shows what it will change first, and changes nothing that is already right. `--dry-run` and `--yes` work as for Claude Code.
- It reads the registration with `codex mcp get diffraction --json`. A registration that runs the same command with `mcp`, such as one the user added by hand, counts as done. Another command is replaced with `codex mcp add`, which owns `config.toml`.
- It runs the same `diffraction` as `setup claude`: `~/.local/bin/diffraction` when that link points at the running CLI, otherwise the CLI's own path.
- It writes its own rules file, `$CODEX_HOME/rules/diffraction.rules`, with one `prefix_rule` that allows `diffraction review`, `thread`, `comment`, `reply`, and `addressed`. Codex runs a command a rule allows outside its sandbox, without asking. No file the user wrote is edited. A file with other text is rewritten whole.
- `diffraction .`, which opens a window, is not allowed, so Codex asks first, as Claude Code does. Approving it lets the command run outside the sandbox and write its handoff file.
- `CODEX_HOME`, or `~/.codex`, decides whose configuration changes. Development and tests point it at a temporary folder.
- Running Codex sessions must be restarted to load the server and the rules.

Verified on Codex 0.174.0 on 2026-12-06:

- A session's shell commands run in a sandbox that cannot write `~/Library/Application Support`. `diffraction .` failed with "Operation not permitted".
- With an allow rule in the trusted repository's `.codex/rules`, the same command ran outside the sandbox and opened the window. `codex execpolicy check` matches the rule setup writes for `diffraction reply`, and does not match `diffraction .` or `diffraction setup`.
- The MCP server wrote replies with no prompt and no sandbox error.
- `setup codex` against a temporary `CODEX_HOME` registered the server, wrote the rules, and found nothing to change on a second run. A registration added by hand with the same command was treated as done.

### Live push

A spike on 2026-11-14 proved live push against Claude Code v2.1.325.
Milestone 3 verified it again on v2.1.326 on 2026-11-16, with Haiku sessions.
The second bug-fix round pushed to Haiku sessions on v2.1.327 on 2026-11-18, including Send Again (issue #46).
The full findings are in `nsillik-tmp/spikes/live-push/FINDINGS.md`.

- Every Claude Code session has an inbox socket for cross-session messaging, on by default since v2.1.224.
- The app writes one JSON line to that socket. No launch flags or plugins are needed.
- An idle session starts a new turn, and a busy session reads the message between tool calls.
- A message never answers a permission prompt; it queues until the user responds.
- The pushed text is a short pointer to the review, not the review itself.
- The agent replies through the CLI or MCP tools, not through the socket.

#### Choosing the session

A review is tied to one agent session, so Send reaches the right session even with many open in the same repo.
Claude Code exports `CLAUDE_CODE_SESSION_ID` and `CLAUDE_CODE_MESSAGING_SOCKET` to its shell commands, and Codex exports `CODEX_THREAD_ID`, so the CLI knows which session ran it.
Each session, live or recorded, knows its agent. The rules below are the same for both agents.

The app picks the target in this order.

1. **The launching session.** When an agent runs `diffraction`, the CLI hands the session id and socket path to the app with the comparison. The window's review is tied to that session.
2. **The first reader.** When no session is tied, the session that first reads the review, through MCP or the CLI, becomes its target for later rounds.
3. **Matching by directory.** Otherwise the app lists Claude Code's sessions with `claude agents --json` and Codex's TUI sessions (see [Codex sessions](#codex-sessions)), and keeps those whose directory is inside the diff's worktree, and not inside a nested worktree or repository. With one match it pushes, with several it shows a picker, and with none it copies the prompt. The picker shows enough to tell sessions apart, such as the session's name, directory, and last activity.

- The toolbar shows the tied session and lets the user change it. Its help names the session's agent, and the picker labels each session with its agent.
- Both agents are listed at once. One agent failing to list hides none of the other's sessions; the picker says which agent could not be listed. If the tied session's agent cannot be listed, the prompt is copied, because whether that session is still live cannot be told.
- A session id is trusted only from the CLI handoff, which carries a trust token. A `diffraction://` link from elsewhere cannot choose the target.
- A tied session must still be live in its agent's listing, with its directory inside the worktree. Otherwise Send falls back to rule 3.
- `!diffraction .` typed into Claude Code passes the session id and socket, because `!` commands get the same variables as the agent's own commands. This was verified on 2026-11-16 on Claude Code 2.1.326.
- A resumed session keeps its id, but gets a new process and a new socket. So a socket recorded earlier goes stale, and the app finds the socket through the live process's registry entry. This was verified on the same day and version.

Sending works as follows.

1. The app finds the target session as above.
2. It reads the session's socket path from `~/.claude/sessions/<pid>.json`.
3. If that file is missing or changed, it uses the socket path from the CLI handoff, or the one `diffraction mcp` recorded from `CLAUDE_CODE_MESSAGING_SOCKET` at startup.
4. The app shows delivery state: sent, waiting on a permission prompt, or picked up.
5. Any failure falls back to copy as prompt.

Delivery state works as follows.

- The socket returns nothing, so "sent" does not prove the session read the message.
- "Waiting on a permission prompt" comes from `waitingFor` in `claude agents --json`, or from a Codex thread's `waitingOnApproval` flag on the background server.
- "Picked up" means the agent has read the review through the CLI or MCP tools.
- A session's `busy` status is not used, because a session can be busy before the push.

The limits are:

- The message format and the session-to-socket registry are not formal public contracts.
- The app keeps a tested range for each agent, now Claude Code v2.1.325 to v2.1.327 and Codex 0.174.0, and copies the prompt outside it. One setting, **Push to untested agent versions**, covers both. It keeps the key it had when it covered only Claude Code, so a choice made earlier stays.
- The message arrives framed as coming from another Claude session, so the prompt must say it is the user's review.
- Sessions in bypass-permissions mode hold pushes for approval unless the user sets `crossSessionInbound` to `accept`. This is from documentation and was not run.
- Sessions inside containers cannot be reached.

#### How milestone 3 builds it

The code is in `Sources/ReviewStore/Delivery` and `WindowReviewModel`.

- The CLI writes `CLAUDE_CODE_SESSION_ID`, `CLAUDE_CODE_MESSAGING_SOCKET`, and `CLAUDE_CONFIG_DIR` into its handoff token file, never into the URL. The app reads them only from a token it redeems, so a link from elsewhere cannot name a session.
- Values that could not be real are dropped: an id that is not letters, digits, and dashes, a relative path, or a socket path too long for `sockaddr_un`.
- A window opened by a session ties its review to that session, as `launch`. Running `diffraction` again from another session ties the open review to that one, unless the user chose its session or chose to copy. A launch never replaces the user's choice.
- `show_review` from a session records its socket. If the review has no tie, that session becomes its target, as `reader`.
- The toolbar's session button, and **Review › Choose Agent Session…**, show the target and open a sheet of the sessions in the worktree. The user can pick one, always copy the prompt, or choose automatically again. A choice is a `user` tie.
- Send lists sessions with `claude agents --json`, and reads each one's registry entry under `CLAUDE_CONFIG_DIR`, or `~/.claude`, for its socket, version, and last activity. A registry entry is used only if it names the same session as the process.
- A session counts as working in the worktree only if no folder between the worktree and its directory holds a `.git` entry. A session in a nested worktree, such as `.claude/worktrees/x`, or in a nested repository works on other changes.
- With several sessions in the worktree, Send opens the same sheet, most recently active first, and sends nothing until the user chooses. The choice is kept for later rounds. If the chosen session has gone, Send opens the sheet again rather than picking one.
- After connecting, the app reads the socket's listening process with `LOCAL_PEERPID`, and writes nothing unless it is the session's own process. A recorded socket path can belong to another session later, because a resumed session gets a new process and socket, and process ids are reused.
- The round is closed first, then the prompt is pushed. A push failure copies the prompt and records the round as copied. The footer says why the prompt was copied.
- The write has a two-second limit, runs on its own thread, and ignores SIGPIPE.
- After a push, the app lists sessions every three seconds for up to ten minutes, until the round is picked up. The footer then says the round was sent, is waiting on a permission prompt, or was picked up.
- `DIFFRACTION_PUSH_ROOT` refuses a push to any session working outside that folder. Development runs set it to a throwaway folder.
- The socket must be a socket owned by the user, and its listener must be the session's process.

Real Claude Code 2.1.326 sessions on Haiku, in throwaway repositories, ran each path on 2026-11-16.

| Case | Result |
|---|---|
| A session ran `!diffraction .`, then the user commented and sent | Pushed to that session, which read the review, made the change, and replied |
| Two sessions in the worktree, nothing tied | The sheet listed both; the chosen one got the push and the later rounds |
| The session sat at a permission prompt when the round was sent | The footer said it was waiting on the prompt, then picked up once the prompt was answered |
| No session at the first send, then one read the pasted prompt, then a second session started | Round 1 was copied; round 2 went to the first reader, with no sheet |
| Only a session in the nested worktree `.claude/worktrees/wt1` | Round 1 was copied, with "no session in this worktree" |
| The user chose "always copy", then two sessions ran `diffraction` on the repository | The review stayed on "copy", and the round was copied |

#### Codex sessions

Issue #87 adds Codex sessions, verified on Codex 0.174.0 on 2026-12-06. A Codex TUI session runs in one of two places.

- **On the shared background server.** A plain `codex` starts its thread on `codex app-server --managed-daemon`, starting the server if it is not running. This is the usual case. The TUI's own process holds no session file; the server holds it, and records the thread's `source` as `vscode` and its `originator` as `codex-tui`.
- **In its own process.** Codex runs the TUI with an embedded server instead when it is given `--no-daemon`, `--remote`, or an option the shared server cannot honour, such as `-c`, `--enable`, `--disable`, `--search`, `--strict-config`, or `--oss`. That process holds the session file, with `source` `cli`. The reasons are from the strings in Codex's binary, and running the TUI with and without `-c` confirmed the main one.

Sessions on the background server:

- The server answers JSON-RPC over a WebSocket on the Unix socket `$CODEX_HOME/app-server-control/app-server-control.sock`, a link to a socket in a private temporary folder. The app connects only if the link and the socket are this user's, and the connected server runs as this user.
- `initialize`, then `thread/loaded/list`, then `thread/read` for each thread, give each thread's id, directory, name, status, and times. The server's version comes from its user agent.
- Only top-level threads with `originator` `codex-tui` are offered. The desktop app runs its own app server, not the shared one, and its threads' originator is `codex_desktop`, so they are not offered even if they appear. The IDE extension's and `codex exec`'s threads, and subagents, are not offered either.
- Connecting and `initialize` have a two-second limit, and so does each later request. A missing or foreign server, or one that does not answer `initialize`, means no sessions from it, and hides nothing else. A server that stops answering or closes after that fails Codex's listing, since the threads it did not describe, such as the tied session, would otherwise look gone. A thread that unloads between the list and its read is left out.
- The default home's server is listed, and the tied session's own `CODEX_HOME` server if it has one.
- The thread's status is kept. `active` with `waitingOnApproval` is shown as "waiting on a permission prompt", as for Claude Code.

Sessions in their own process:

- A live session is a `codex` process that holds its session file open: `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl`. The app reads each `codex` process's open files with libproc, and the home is taken from the file's path, so sessions under any `CODEX_HOME` are found.
- The file's first line, `session_meta`, gives the thread id, directory, `source`, version, and start time. Only `source` `cli` is offered, which leaves out the background server's own threads, subagents, and `codex exec`. A process that holds several files offers each CLI session once.
- Names come from `$CODEX_HOME/session_index.jsonl`, where the last line for a thread wins. Last activity is the session file's modification time. Codex does not say what such a session is doing.

Both:

- A thread found both ways is listed once, with the server's status.
- A push runs `codex queue --thread <thread id> --message <prompt>`, under the session's `CODEX_HOME`, with the variables that name the app's own session or sandbox removed, and with the `PATH` the app found its tools with, so an npm-installed `codex`, a `node` script, runs from an app opened in Finder. It has a 20-second limit. `claude` gets the same `PATH`. `codex queue` writes to Codex's queue database through the shared server, and whichever process runs the thread takes it.
- The launch tie comes from `CODEX_THREAD_ID` and `CODEX_HOME`, which Codex exports to shell commands on the background server too. Codex has no inbox socket. When both agents' variables are set, as when one agent runs inside the other's shell, the nearer agent process among the CLI's ancestors decides. Claude Code installed with npm runs as `node`, and is recognized by its script, from `@anthropic-ai/claude-code` or a `claude` link. A `node` process that is neither stops the walk, and Claude Code wins when no agent is recognized with confidence.
- A version's prerelease or build suffix, as in `0.175.0-alpha.2`, is ignored, so it counts as its release: untested unless the release is in the range.

Real Codex 0.174.0 sessions on GPT-6-Astra, in throwaway repositories, with a development build and store, ran each path on 2026-12-06. The first four ran in their own process, started with `-c` and low reasoning. The rest were plain `codex` sessions on the background server, at the configured high reasoning, with the development MCP server from the repository's `.codex/config.toml`.

| Case | Result |
|---|---|
| Own process: a session ran `diffraction .`, allowed by a rule, then the user commented and sent | Pushed to the idle session, which read the review over MCP, made the change, and replied; the footer said picked up |
| Own process: no session at the first send, then a session read the pasted prompt over MCP | Round 1 was copied with "No agent session is working in this worktree"; the reader was tied, with its agent |
| Own process: round 2 sent while that session ran a 45-second command | Pushed with no picker; the session took the prompt after its turn ended, made the change, and replied |
| Own process: the session picker | Listed the session with a Codex label |
| Server: the session picker | Listed the session, Idle, with a Codex label |
| Server: one idle session in the worktree, nothing tied | Pushed; the TUI showed the prompt as the user's message and ran it as a normal turn |
| Server: round 2 sent while the session ran a 45-second command | Pushed; the footer noted the agent was still working; the TUI ran the prompt after the turn ended; the MCP reader tie and the reply recorded the thread id from `_meta` |
| Server: round 3 sent while the session waited on an approval | The footer said the session was waiting on a permission prompt. Declining with Esc interrupted the turn, and the prompt stayed queued until the session's next turn ended, then ran |

- `CODEX_THREAD_ID` was set in a shell command the background server ran.

Limits:

- When a TUI quits, the server keeps its thread loaded until the thread has had no client and been idle for a while, about a minute here (`thread_unload_delay_secs`). A push in that window would run in a thread nobody watches. Nothing the server reports tells such a thread from one a TUI shows.
- After the user declines an approval with Esc, the queued prompt waits for the session's next turn.
- The desktop app's sessions are out of scope.
- The session file, its index, the background server's protocol, and `codex queue` are not formal public contracts.

Claude Code channels also work, but they need a development flag on every launch and cannot attach to a running session.
Channels are set aside unless custom channels leave that gate.
A plugin monitor is a possible backup path if the inbox format changes, but it is unverified.

- It ran only when loaded at launch with `--plugin-dir`.
- Arming it in a running session with `/reload-plugins` was not tested.
- It uses the `experimental.monitors` manifest key, which is also not a stable contract.
- It needs a `diffraction watch` command, which is not planned.

## Open questions

- **Session matching**: decide how to pre-select "the session that wrote the code" when several sessions share a worktree, and which session receives a review of a PR that has no local worktree.
- **Version range**: decide how each agent's tested range widens as Claude Code and Codex release.
- **Codex threads without a TUI**: find a way to tell a thread a TUI shows from one the background server keeps loaded after its TUI quit.
- **Bypass-permissions sessions**: confirm the documented hold-for-approval behaviour by running it.
- **Relinking**: decide how a review finds its repo after the repo directory moves, for example by root commit and remote URL.
- **Large rounds**: the Swift writer was measured at 23 changed files; measure a round of hundreds of files, and decide whether to pack a long review's loose objects.
- **Sandboxed CLI**: check whether a sandboxed shell command can post the cross-process change notification.
- **Re-anchoring labels**: the real-history test set was labelled by model agents; tune further only against a fresh, human-checked set, and replay it against milestone 3's rules.
- **Hidden anchors**: a comment anchored inside a collapsed region should force that context open; this is not built.
- **Large reviews**: `show_review` allows results up to 200,000 characters; a review larger still is saved to a file by Claude Code. Decide whether to split very large reviews.

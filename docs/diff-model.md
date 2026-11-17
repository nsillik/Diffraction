# Diff Model

The diff model is the contract between the Git module, the highlighter, and the diff view.
The code is in `Sources/Git/Diff` and `Sources/Highlighting`.

## Types

| Type | Module | Built by | Read by |
|---|---|---|---|
| `Comparison` | Git | The URL scheme and the CLI | The window model |
| `ResolvedComparison` | Git | The Git module, per document | The window model, the view's title |
| `DiffDocument` | Git | The Git module, through `DiffDocumentBuilder` | The window model, the diff view |
| `DiffFile`, `FileSide`, `Hunk` | Git | The Git module | The sidebar, the diff view |
| `DiffRow` | Git | `DiffDocumentBuilder` | The diff view |
| `FileContent` | Git | The Git module, on request | The diff view, the highlighter |
| `HighlightedText` | Highlighting | The highlighter | The diff view |

- `Comparison` is what the user asked for, as the URL carries it.
- `ResolvedComparison` pins both sides: a base commit, merge base, or empty tree, and a head commit, the index, or the working tree.
- A `rev` with `...` compares the merge base with the right side. A `rev` with `..` compares the left side with the right side. Any other `rev` is one commit against its first parent, or the empty tree for a root commit.
- A document lists files in display order, which is also the sidebar's order.
- A file's `content` says whether it has text rows or is shown as a notice: binary, too large, a collapsed untracked directory, a submodule, not available locally, or generated.
- A generated file, `.generated(added:removed:)`, keeps its counts but not its hunks. The loader marks a text file generated if `git check-attr` says `linguist-generated`, or if it has a lockfile's name (`GeneratedFiles.names`) and the attribute is not unset. `Repository.shownGeneratedPaths` lists the ones the reader chose to see, which load as text.
- `lineCounts()` counts a generated file's counts with the rest.
- Untracked files have status `untracked` and no old side.
- A rename or copy keeps its source in the status and in the old side's path.

## Rows

- Every file starts with a header row.
- A text file then has collapsed rows for unchanged regions, and line rows for each hunk.
- A region of fewer than four unchanged lines (`DiffDocument.shortestCollapsedRegion`) is shown as context rows instead, because a collapsed row is about as tall as one and a half lines.
- Any other file has one notice row after its header.
- A line row shows at most one old-side line and one new-side line.
- A context row shows the same line on both sides.
- A change row shows a removed line, an added line, or both. A side without a line is filler.
- A run of removed lines and the run of added lines after it are paired row by row.
- A pure rename or mode change has no hunks, and shows the whole file as one collapsed row, or as context rows if it has fewer than four lines.
- A collapsed row stores the first hidden line on each side. The count runs to the next row that shows an old-side line, which is the next hunk or a revealed line, or else to the end of the file.
- Line numbers are 1-based everywhere, as git prints them.

A row is 20 bytes: an id, a file index, two line numbers, and a kind.
A 100,000-line diff holds about 2 MB of rows.
Text, colours, and hidden counts are derived, not stored.

## Expanded context

- A document records the unchanged lines the reader chose to show, in `revealedLines`: old-side line numbers per file, as sorted ranges.
- `revealing(_:)` lays those lines out as context rows, splitting collapsed rows around them. A hidden part shorter than four lines is shown too.
- Rows outside the split regions keep their ids, and the new rows get fresh ids from `nextRowID`. Hunks and files move with their rows.
- Revealed lines sit outside every hunk, so a hunk's rows are still exactly git's.
- A refresh carries revealed lines through the old side's line map, before rows are matched, so revealed rows that show the same lines keep their ids. A line that changed or left is no longer revealed.
- A reload, which has no line maps, carries them by path and line number (`carryingRevealedLines(from:)`).
- The window treats a reveal as a new document of its own generation. A refresh built before the reveal is refused, and the window reloads (see [tech stack](tech-stack.md#expandable-context)).

## Layouts

- A document is laid out side by side or unified (`layout`). Builders make side-by-side documents.
- The two differ only in change rows. Unified, each run of change rows becomes its removed lines, one per row, then its added lines, one per row. Every other row is the same in both.
- `laidOut(_:)` converts either way in one pass, and returns a map from each previous row to the rows that show its old and new lines. A change row whose lines are the same in both layouts keeps its id; every other change row gets a fresh one.
- A refresh lays the next document out like the previous one before matching rows, so refresh mapping, row ids, and revealed lines work the same in both. A reload does the same, after carrying revealed lines.
- `pairedLines(file:)` gives the removed and added lines that side-by-side rows pair, in either layout, for word-level highlights.

## Ignoring whitespace

- `Repository.ignoresWhitespace` makes a document leave out whitespace changes, as `git diff -w` does, and the document records it in `ignoresWhitespace`.
- The hunks are worked out from the document's own patch (`IgnoringWhitespace`), not from a second `git diff -w`. A second command would read each working-tree file again, and an agent's write between the two reads would give hunks of one version with line counts of another. Git's `index` line cannot catch that, because git hashes a file and reads its content separately.
- Within each change block, removed and added lines that are equal once spaces, tabs, carriage returns, vertical tabs, and form feeds are dropped are paired as a longest common subsequence and become unchanged. Hunks are then formed again with three lines of context.
- This matches `git diff -w` except where git would pair lines across two change blocks, which needs lines that moved as well as changed whitespace, or where it picks a different one of two lines that are equal without whitespace. Both answers show the same number of changed lines. A test compares the two on seeded edits.
- Each hunk body is read by its line counts, so a blank context line that `diff.suppressBlankEmpty` prints empty is still context.
- A file whose only changes are whitespace keeps its place with no hunks, and shows as unchanged lines.
- Context rows can then show lines that differ in whitespace, each side its own text.

## Identity

- A row is identified by the old-side and new-side lines it shows, not by its index.
- Each row also has a `RowID` for caches and placed views, such as comment threads.
- A window's first document gives every row a fresh id, from 0, with generation 0.
- Every later document in the window is built following the previous one: `DiffClient.document` takes it as `following`, and a refresh passes it too. The new document's generation is one more, and its fresh ids start at the previous `nextRowID`.
- A refresh keeps the id of each row that the row mapping marks as the same, and gives every other row a fresh id.
- `nextRowID` carries over between documents, so an id is never reused in a window.
- A file is identified by its display path, which is unique within a document.
- File content is identified by its full blob id.
- Working-tree new sides use the blob id git reports, because they are rebuilt from the base plus the patch.
- Untracked files are hashed in process, as `git hash-object --no-filters` would hash them.
- A highlight is identified by the blob id and the language, because one blob can appear under two names.

The row mapping and line maps belong to the Git module (see [tech stack](tech-stack.md#row-identity-and-live-refresh)).

## Loading

- `DiffClient.document` resolves a comparison and builds its document, following the window's previous document if there is one.
- `DiffClient.content` loads one side of one file, and is called as files near the viewport.
- Each side's line count is known when the document is built, so rows never change when content arrives.
- Building a document reads every kept base blob once, to count its lines, and leaves it in a content cache.
- A new working-tree side is rebuilt from its base and `DiffFile.patch` when it is first requested, and its blob id is checked.
- A file over 10 MB on either side is too large. Its size comes from its base blob and its patch.
- Files are in sidebar order (`PathOrder`): top-level files first, then each directory, compared as Finder compares names.
- `HighlightClient.highlight` takes requests in priority order and yields one result per request, in completion order.
- Every request gets a result. A file that cannot be coloured gets plain text and says why.
- Cancelling the task that reads the results cancels the remaining work.

Previews use sample values: `DiffClient.sample` and `HighlightClient.preview`.
Tests must set each client they use, because the test values report an issue when called.
The live highlighting value uses Tree-sitter (see [tech stack](tech-stack.md#syntax-highlighting)). The live Git value arrives with the Git work in milestone 1.

## Refresh

- A window asks its `DocumentRefresher` for the next document after the one on screen, applies the update, and asks again.
- `next(after:)` waits for a change, builds the next document, and maps its rows from the given one.
- A `DocumentUpdate` holds the new document and a `RowMapping` with one `RowFate` per previous row: same, changed, or gone.
- Rows that are the same keep their ids in the new document.
- Asking for one update at a time is what keeps one refresh job running at a time.

The contract has four more rules.

1. A window creates its refresher before it loads its first document. The refresher records changes from the moment it exists, so a change made during the first load is not lost. Each call keeps what the next job needs from the given document, such as its untracked files, before it waits.
2. A job that fails runs again: after the changes that arrived during it, or else once more after a short pause, because a file caught mid-write can fail git. An error that persists is thrown from `next(after:)` once, and the next call waits for the next change.
3. Cancelling the task that waits in `next(after:)` ends only that call, with `CancellationError`. Pending changes are kept, and a job that was cancelled part way is run again by the next call.
4. Every job resolves the comparison again, including `HEAD` for working-tree and staged comparisons. A base that moves is mapped like any other change, through old-side line maps.

The refresher stops watching when it is released.

The live refresher works as follows.

- `LiveDocumentRefresher` is fed by `RepositoryWatcherClient`, which uses FSEvents.
- A job starts 30 ms after the first change of a burst.
- A refresh loads the next document in full, following the previous one, then maps rows with per-side `LineMap`s. The old side is an identity map while its blob is unchanged.
- A new side whose path vanished is linked to an appeared one at 50% line similarity, as a rename.
- The previous version of an untracked file cannot be read again once the file changes, so each refresher keeps its own copy of its window's untracked text files. The untracked byte budget bounds it.
- A refresher that stops for a reason other than cancellation throws `RefreshError`: `watcherStopped` or `repositoryMoved`.
- Exact means the same bytes, carriage return included. Line hashes only find candidates, and equal hashes are confirmed byte by byte.
- A line-map gap whose edit distance passes 1,000 is treated as replaced, which bounds its trace near 8 MB. Patience anchoring runs on an explicit stack, not recursion.
- `RowMapping.row(forPreviousRow:side:in:current:)` carries a cursor or a selection end to the row that shows the same line.

## Caches

- `ContentCache` keeps file content by blob id, up to 128 MB. `HighlightCache` keeps highlights by blob id and language, up to 256 MB.
- Both count everything an entry holds against their bound, line indexes included.
- Both are shared by every window, and drop the least recently used entries past their bound.
- A working-tree version, which is a rebuilt new side or an untracked file, is superseded as soon as an agent writes the file again.
- The content loader marks working-tree versions with `ContentRetention.shared`.
- Each window's refresher holds the blobs of the document on screen, on every `next(after:)` call, and releases them when the window closes.
- A working-tree version that no window holds leaves both caches at once, rather than waiting for the bound.
- Committed blobs never change, so they stay under the least-recently-used bound.
- A version loaded during a refresh but never shown is not held, so it waits for the bound like a committed one.
- Marking is O(1). Working-tree ids that no window holds are forgotten all at once past 100,000, and their content waits for the bound. A document load marks its versions before its window holds them, so the limit is far above the files in a realistic diff.
- A load or highlight that finishes after its version was released adds it back, and it then waits for the bound. Values are copies, so stale content is never shown.
- Release notifies the caches just after the registry updates. If another window starts holding the same version in that moment, the caches may still drop it, which costs one reload.

## Threading

- Documents, file content, and highlights are immutable `Sendable` values.
- Running git, parsing, building documents, loading content, and highlighting all run off the main actor.
- The main actor holds the current document, a cache of loaded content by blob id, and a cache of highlights by key.
- The main actor applies a refresh only if its mapping was built from the document on screen.
- The Git and Highlighting modules are nonisolated. The diff viewer and app default to the main actor.

## Sample

`SampleDiff` is a real working-tree diff, recorded from a scratch repository with the pinned diff flags.
It covers a modified file with two hunks, a 1,100-line file with three hunks, a rename with edits, added, deleted, and untracked files, a mode-only change, and a binary file.
It also has an untracked file over the size limit and a collapsed untracked directory, added by hand.
New sides are rebuilt from the base plus the patch, and the tests check them against git's blob ids.

## Modules

| Target | Contents | Isolation |
|---|---|---|
| Git | The diff model, `DiffClient`, and the sample. | Nonisolated |
| Highlighting | `HighlightedText`, `HighlightClient`, the Tree-sitter wrapper, and the query files. | Nonisolated |
| DiffViewer | The diff view. Depends on Git and Highlighting. | Main actor |
| `Packages/Grammars` | A local package of C targets: Tree-sitter core and the grammars. | Not Swift |

- Highlighting is a first-party target, because Tuist adds `-suppress-warnings` to external packages, which conflicts with warnings as errors.
- The Grammars package holds only C, compiled with warnings off.
- `scripts/vendor-grammars.py` generates the package, and the query files in `Sources/Highlighting/Queries`.
- The CLI never links Highlighting, DiffViewer, or Grammars.

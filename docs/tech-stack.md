# Tech Stack

Diffraction is a native Swift app for macOS 26.
The minimum version rises to macOS 27 only if a must-have feature needs it.

## Choices

| Area | Choice | Reason |
|---|---|---|
| UI shell | SwiftUI | Windows, sidebar, toolbars, and comment threads are standard UI. |
| Diff view | A custom row-based AppKit view drawn with Core Text, wrapped for SwiftUI | A spike showed it stays aligned and fast up to 100,000 diff lines, where TextKit 2 does not. |
| Architecture | Observable models with the Dependencies library | Testable logic without forcing the AppKit diff view into a reducer. |
| Git access | Shell out to `git` and `gh` | Respects the user's config and credentials, and avoids libgit2. |
| Diff computation | Git's line diff, plus in-app word-level highlights | Output matches what git shows everywhere else. |
| Syntax highlighting | Tree-sitter through our own thin wrapper over its C API | A spike showed it is faster than SwiftTreeSitter, cancellable, and current with the core. |
| Image diff | Core Image | Difference and split modes map to built-in filters. |
| Storage | SQLite via SQLiteData | One database shared by the app, the CLI, and the MCP server. |
| Comment text | Markdown, parsed by swift-markdown and drawn by our own SwiftUI renderer | Agents write Markdown, and our renderer decides what untrusted text may do (see [agentic features](agentic-features.md#markdown)). |
| CLI and MCP | One Swift executable with a hand-rolled MCP server | `diffraction mcp` serves MCP over stdio from the same binary as the CLI, with no MCP dependency. |
| Live refresh | FSEvents, debounced and filtered | Native watching of the working tree and `.git`. |
| Distribution | Developer ID, notarised, not sandboxed | The sandbox fights running `git` and `gh` against arbitrary repos. |

## Project and modules

The project is managed by Tuist, which is installed and pinned through mise.

| Module | Contents |
|---|---|
| Git | Running `git` and `gh`, resolving comparisons and PRs, and the parsed diff model. No UI. |
| Diff viewer | UI only: the AppKit diff view and word-level highlights. |
| Highlighting | Syntax highlighting: the Tree-sitter wrapper and its query files. No UI. |
| Review store | The SQLite database, comments, reviews, the review object folders, anchoring, and change signalling. |
| Review UI | Comment threads, the composer, and the Markdown renderer, shared by the inline threads and the inspector. |
| App | SwiftUI shell, window models, image diff views. |
| CLI | Launcher, review commands, MCP server. |

- The CLI works when the app is not running.
- The CLI links the Git and review store modules, and never the diff viewer.
- The app has one observable model per window, with child models for the sidebar, the diff document, and the review.
- The app creates each window itself, as an `NSWindow` hosting SwiftUI, so a repeated request focuses the existing window.
- SwiftUI scenes provide only settings and menus. SwiftUI's `openWindow` is a view action, and URLs arrive at the app delegate, sometimes before any view exists.
- A window's style is set before its SwiftUI content, or the toolbar lacks the sidebar toggle.
- Testing strategy is decided per module.
- Git module tests run real git against repositories that each test creates in a temporary folder, with the user's and system config ignored.
- App tests are hosted by the app, which skips its bare-launch open panel under tests.

## Diff view

A spike on 2026-11-14 prototyped two foundations and measured them up to 100,000 diff lines across 175 files.
The full findings are in `nsillik-tmp/spikes/diff-view/FINDINGS.md`.

The diff view is one scroll view of recycled row views drawn with Core Text.
Comment threads and sticky file headers are real views placed among the rows.
Each row holds both sides, so side-by-side alignment holds by construction.

| At 100,000 lines | Custom rows | TextKit 2 |
|---|---|---|
| Jump to a row (median) | 18 ms | 354 ms |
| Insert a comment | 9 ms | 276 ms |
| Relayout after a refresh, with the row mapping given | 41 ms | 2,941 ms |
| Slow scroll, frames over budget (of 576) | 8 | 1 |
| Fast fling, frames over budget (of 576) | 39 | 136 |
| Memory after scrolling | 97 MB | 447 MB |
| Memory at end of run | 358 MB | 623 MB |
| Rows misaligned after jumps | 0 | 2,240 of 2,240 |

- TextKit 2 was rejected because two side-by-side text views estimate unseen heights differently and drift out of alignment.
- The custom view must implement what a text view gives for free: selection behaviours, find, and accessibility.
- Find was to use the system find bar through a custom `NSTextFinderClient`. Milestone 4 searches the whole changeset instead, with its own engine (see [Search](#search)), because text not yet loaded has to be searched too, and the find bar works one text client at a time.
- Accessibility is the hardest part, and VoiceOver testing starts in the first diff milestone.
- The spike estimated 9 to 10 weeks to bring the custom view to v1 quality.

The figures need these caveats.

- The refresh figure is view-side relayout only. The harness told the view how many rows were inserted above the viewport.
- A real refresh must work out which new rows match which old rows. That mapping was not built.
- Running git, parsing, and highlighting were not part of the refresh figure.
- About 240 MB appeared at the first comment insert at every size. A follow-up spike showed it is a transient that is avoidable (see [Inline threads](#inline-threads)), so the end-of-run memory figures overstate both candidates.
- On slow scrolling the custom view missed the frame budget more often than TextKit 2: 4 to 10 frames against 1 to 2.
- Those misses come from drawing rows as they enter the viewport. Real highlighting adds cost at that moment unless it is ready beforehand.
- Horizontal flings on long lines missed the budget on almost every frame (13 ms median), because every visible row redraws.

The spike measured 1,000, 10,000, and 100,000 diff lines, plus one file of very long lines.
It used synthetic diffs, random colours in place of Tree-sitter, and programmatic scrolling.
All results came from macOS 27 on an M4 Max, while the target is macOS 26.
Unified layout was built but not benchmarked.
Find, gutter drag-select, and most selection behaviours were assessed but not built.

### How milestone 1 builds it

The code is in `Sources/DiffViewer`.

- `RowLayout` holds row tops as a prefix sum. Finding a row, the visible rows, and the sticky header are binary searches.
- Row views are recycled by `RowID`. A row draws only when something it shows changes: text, colours, line numbers, the cursor, the selection, the width, or the theme.
- A row's flat colours are layer backgrounds and cost no bitmap. Only the gutter and each side's text are bitmaps.
- The cursor is a tint layer and a bar layer, so moving it draws nothing.
- Each side's text is a layer inside a clipping layer. Both sides scroll sideways together, and the gutters stay put.
- Scrolling sideways moves the text layers. A line up to 4,096 points wide is drawn whole, so it never redraws.
- A wider line draws a window three viewports wide around the visible part, and redraws when the window is left.
- Lines over 1,024 UTF-16 units are typeset in chunks of about 256. A chunk is styled and typeset only when drawn or hit-tested.
- Typeset lines are cached up to 3,000 lines and 8 million UTF-16 units in all. Styling every chunk up front held about 300 MB on the long-lines sample.
- A chunk of printable ASCII is as wide as its length times the font's advance. Other chunks are measured. Chunks never split a composed character.
- Tabs are four characters wide from the start of the line. In a chunked line they are measured from the chunk's start, which can misplace them slightly.
- A horizontal trackpad gesture keeps the axis of its first event, through its momentum. Shift with a mouse wheel scrolls sideways.
- File headers are real views among the rows. One more view sticks below the toolbar, at the scroll view's automatic top inset.
- The model loads both sides of the files nearest the viewport, at most four at a time, then highlights them in one batch, nearest first.
- Every side whose text is loaded ends with the highlighter's answer. The queue of sides waiting for a batch is rebuilt from every loaded side without an answer whenever the document changes, so a refresh never drops a request, and colours a prefetch cut off are asked for after the swap (issue #49).
- A batch stays running through a refresh while any of its unanswered requests is for text the new document shows, so a stream of refreshes cannot starve it. A batch left with only older versions, such as of a file an agent is editing, is stopped, and the new version does not wait for it.
- The model calls `DiffClient` and `HighlightClient` from `@concurrent` functions. With approachable concurrency, a nonisolated async closure runs on its caller's actor, and the preview highlighter does all its work when called.
- DiffViewer is a static framework. The linker drops an object file nothing references, with the Objective-C overrides in it, so `NSView` overrides live in files that are referenced.
- A live refresh is applied only if its mapping starts from the document on screen. The cursor and the selection follow their lines through the mapping.
- When the cursor's line is gone, the next surviving row takes its place. A selection shrinks to the lines that survive: a gone first end moves to the next surviving row and a gone last end to the previous one. A selection none of whose lines survive is cleared.
- A refresh that moves the cursor to another file, as when a file is caught empty mid-write, remembers its file and line. If they come back within 20 refreshes and the reader has not moved the cursor, it returns there.
- Refreshes wait while the mouse button is down, because a drag holds its anchor as a row of the document on screen.
- The view anchors on the cursor's row if it is on screen, and otherwise the top row, keeps it at the same height, and tiles once after restoring the scroll position.
- Row views are kept by row id. A text bitmap is keyed by a fingerprint of the line's bytes and colours, not its blob, so a line kept by a refresh redraws only if its line number changed.
- Before swapping documents, the window loads the visible files' new text and colours for up to 250 ms each, so an edited file does not flash placeholders. At the limit the work is cancelled.
- While a side's new text loads, or if it fails to load, the view shows the previous version's lines through the link's line map, `LineMap.source(of:)`. Under a writer that never stops, git can read a file mid-write and the new side then fails to rebuild; the file stays readable instead of showing failures.
- A refresh keeps loads for blobs the new document still shows, and cancels the rest.
- A reload has no mapping, so the cursor follows the same file and line, preferring the old side, whose numbers do not shift when lines are added above.
- The window creates its refresher before its first load. A failed job is logged and the next change is waited for; three failures in a row are reported in the sidebar until a refresh succeeds.
- A refresher that stops for good, such as after the repository moves, is reported with Try Again. The window checks every five seconds whether the repository is back, and then reloads and starts a new refresher.
- In Release, under a writer that never stops, applying a refresh took 4 ms median (p95 16 ms) on the main thread at 5,000 rows, and 6 ms (p95 16 ms) at 80,000 rows. The spike measured 7.9 ms at 101,000 rows.
- Accessibility exposes each visible line side as static text, each header as a view, and the cursor as the focused element. The per-side `NSAccessibilityNavigableStaticText` is still to build.

Benchmark runs on 2026-11-15 measured the built view at 100,015 diff lines in 85 files, against the spike's custom view at 100,000.

| At 100,000 lines | Milestone 1 | Spike |
|---|---|---|
| First frame, with placeholders | 48 to 69 ms | 23 ms, with text |
| Visible text and colours ready | 84 to 114 ms | Not measured |
| Slow scroll p50 / p95, frames over budget (of about 600) | 1.0 to 4.1 / 3.2 to 7.2 ms, 0 to 12 | 2.8 / 6.4 ms, 8 |
| Fast scroll p50 / p95, frames over budget | 3.6 to 4.4 / 4.3 to 8.4 ms, 2 to 31 | 4.0 / 8.7 ms, 39 |
| Horizontal fling at 400 points per frame, p50, frames over budget | 0.05 to 0.3 ms, 0 | 13 ms, almost all |
| Jump, three frames, p50 | 37 to 39 ms | 18 ms |
| Memory after scrolling | 156 to 157 MB | 97 MB |

- The runs used `-DiffractionBenchmark` on a Release build, on the same M4 Max as the spike, with macOS 27.
- The ranges span seven runs by two agents, at load averages of 7 to 19 where recorded. Slow-scroll p50 varied fourfold between runs of the same code, so compare frames over budget more than p50.
- Text loads asynchronously, so a jump draws placeholders and then redraws when the text arrives. The spike's rows carried their text, so its jumps drew once.
- Memory includes about 94 MB the app holds before the diff exists.

The long-lines sample is one file of 1,000 lines of 2,000 to 20,000 characters, plus three of 200,000 (`-DiffractionSample long`). It does not meet the budget yet.

| Long lines | Before bounding the cache | After |
|---|---|---|
| Slow scroll p50, frames over budget | 3.7 ms, 29 | 3.1 to 4.0 ms, 24 to 36 |
| Fast scroll p50, frames over budget | 6.4 ms, 39 | 8.5 to 8.9 ms, 340 to 410 |
| Horizontal fling p95, frames over budget | 51 ms, 168 | 49 to 51 ms, 167 to 169 |
| Memory after scrolling, at the end | 418 MB, 438 MB | 254 to 276 MB, 119 to 190 MB |
| Visible text ready | 1,458 ms | 1,400 ms |

- Row bitmaps hold only 6 to 8 MB. The 300 MB was the typesetting cache, which styled every chunk of every line it had seen.
- Fast scrolling got slower because a 23-million-unit file no longer fits the cache. Holding it all again took fast scrolling to 30 frames over budget, at 333 MB.
- A fling redraws every long row's three-viewport window about every two frames, and committing those bitmaps dominates the main thread.

### Word-level highlights

The code is `WordDiff` and the word changes in `DiffViewModel`.

- A line splits into tokens: runs of letters, digits, and underscores, runs of spaces and tabs, and single other characters. Letters outside ASCII and both halves of a surrogate pair count as letters.
- A removed line and the added line paired with it are compared token by token: the common prefix and suffix first, then a longest common subsequence over the rest. Tokens outside it changed.
- Changed tokens separated only by whitespace merge into one range, so a changed phrase reads as one highlight.
- A pair whose non-whitespace text is less than 30% shared gets no word highlights, because the whole line changed.
- Lines over 1,000 UTF-16 units get none, and a comparison table is limited to 160,000 token pairs.
- With whitespace ignored, whitespace tokens are left out before comparing.
- Each file is compared once both sides' text is loaded, in one task off the main actor that yields every 256 pairs, and the result is kept by the file's two blob ids and the whitespace setting. It is released with the text it came from.
- A side's word changes are part of its text key, so a row redraws when they arrive. A previous version shown while new text loads gets none.
- The renderer fills each range with a rounded tint and underlines it in the colour of the gutter's `+` or `−`.
- The tints are part of the highlighter's theme, so every syntax colour is checked against them. Contrast with the dark syntax colours leaves the dark tints little room to differ from the line's, and the underline carries the change in every appearance. It also keeps colour from carrying meaning alone.
- To make room for the tints, a few syntax colours moved slightly toward black in light appearances or white in dark ones, keeping their hue: 6 light colours by at most 13 levels in any channel, 5 dark colours by at most 18, and 12 and 10 increased-contrast colours by at most 11.

### Expandable context

- Revealed lines are part of the document (see [diff model](diff-model.md#expanded-context)), so navigation, selection, comments, and refresh treat them as ordinary context rows.
- Expanding builds the new document on the main actor. It copies the row array once and moves the expanded file's hunks; other files keep their rows and ids.
- The model swaps the document without touching loaded text, since the files are the same, and gives it the next generation. The cursor and selection move through a row map.
- The view keeps the top of the viewport in place, and scrolls only if the cursor was on the expanded row and leaves the screen.
- A collapsed row's label and buttons are one bitmap. Drawing and hit-testing share one layout function, so a click lands on the button that is drawn.
- A cursor on a row that spans both sides has its bar at the row's leading edge, clear of the buttons.
- A reveal ends the refresh loop's wait, so the loop asks the refresher again after the revealed document. Pending changes stay pending, and a job cancelled part way runs again, so the next change applies with no refusal or reload.
- A refresh job that finishes just before a reveal still returns a mapping from the generation before it. The window refuses it, as it refuses any stale mapping, and then reloads, because the job's changes are on disk and the refresher has counted them as shown. Before milestone 4 a refused update was dropped until the next change.
- That reload marks the files it changed in the sidebar, by blob and status, as the refresh would have. It does not prefetch, so an edited file can show placeholders for a moment.
- Replacing the refresher, for the whitespace toggle or a pinned base, ends the loop's wait on the old one and reloads. The loop waits for that reload, then asks the new refresher, so the old one's next job is never run and refused.

Benchmark runs on 2026-11-16 measured both features at 100,020 diff lines in 125 files (105,595 rows), in Release, on the M4 Max, at load averages of 5 to 23.

| At 100,000 lines | Main | Milestone 4 | Every pair marked (`edits`) |
|---|---|---|---|
| Visible text and colours ready | 78 to 90 ms | 78 to 81 ms | 79 to 84 ms |
| Slow scroll p50 / p95, frames over budget (of 600) | 1.8 to 2.3 / 4.2 to 5.3 ms, 1 to 16 | 2.4 to 2.5 / 4.1 to 4.4 ms, 1 to 2 | 2.0 to 2.2 / 3.9 to 4.2 ms, 1 to 2 |
| Fast scroll p50 / p95, frames over budget | 4.6 to 5.0 / 6.4 to 7.3 ms, 5 to 20 | 4.9 / 6.7 to 6.8 ms, 4 to 11 | 4.6 to 4.9 / 6.5 to 6.6 ms, 4 to 8 |
| Horizontal fling p50, frames over budget | 0.2 ms, 0 | 0.2 ms, 0 | 0.1 to 0.2 ms, 0 to 1 |
| Jump, three frames, p50 | 15 to 19 ms | 17 to 19 ms | 16 to 19 ms |
| Memory after scrolling | 131 to 132 MB | 131 to 133 MB | 148 to 150 MB |

- The runs alternated main and this milestone, three of each, so load affected both alike. Every difference is within run-to-run noise.
- The `edits` sample marks words on every changed pair: 14 marked sides on its first screen, against 2 for `synthetic`. Its extra memory is the larger typesetting and word-change state.
- Showing every hidden line of a collapsed row took 10 to 12 ms median (p95 13 to 14 ms) on the main thread, for the new document, the layout, and the frame that draws it.
- Word comparison runs off the main thread and was not timed on its own.

### Unified layout

- Unified is a layout of the document (see [diff model](diff-model.md#layouts)), not of the view, so navigation, selection, comments, refresh mapping, and revealed lines keep working on rows that show at most one line per side.
- `ColumnLayout` in unified mode gives both sides the whole width, and a gutter of two number columns and the mark. Each row draws only the side it has text for, the new side for context, and never draws filler.
- `DiffNavigation` takes a `unified` flag: every line row is a stop, and a cursor on a row without a line on its side moves to the side the row has.
- A selection keeps its side, as the selection model already does. Unified, a context row shows both sides' line, so a selection on either side highlights it.
- Hit-testing gives a change row its own side, and a context row the side of the number column under the point, or the new side over its text.
- Switching builds the other layout on the main actor and replaces the document as a reload does, with the layout map in place of a line locator.
- The layout is remembered under `DiffLayout` in user defaults. Only views write it, so app tests, which run in the app, never change it.

Benchmark runs on 2026-11-16 measured both layouts on the `edits` sample at 100,020 diff lines, in Release, on the M4 Max, at load averages of 6 to 11, alternating three runs of each.

| `edits:100000` | Side by side (105,595 rows) | Unified (125,431 rows) |
|---|---|---|
| Visible text and colours ready | 78 to 84 ms | 69 ms |
| Slow scroll p50 / p95, frames over budget (of 600) | 2.2 to 2.5 / 4.1 to 4.3 ms, 0 to 3 | 1.4 to 1.9 / 3.1 to 3.5 ms, 0 to 8 |
| Fast scroll p50 / p95, frames over budget | 4.7 to 4.9 / 6.5 to 6.7 ms, 4 to 7 | 4.2 to 4.6 / 6.8 to 7.2 ms, 5 to 7 |
| Horizontal fling p50, frames over budget | 0.2 ms, 0 | 0.2 ms, 0 |
| Jump, three frames, p50 | 15 to 20 ms | 12 to 13 ms |
| Showing all of a collapsed row, p50 | 11 ms | 7 to 8 ms |
| Switching layouts, p50 / max | 18 to 19 / 22 to 23 ms | 19 to 20 / 23 to 26 ms |
| Memory after scrolling | 147 to 152 MB | 141 to 146 MB |

- Each unified row draws one side, so it draws less per row than side by side, though there are 19% more rows.
- Switching layouts redraws every row on screen, because each row's geometry changes, and lays out every row again. It took just over one 60 Hz frame at this size, once per switch.

### Search

The code is `DiffSearch` and `DiffViewModel+Search.swift`.

- A search goes through the files in order, off the main actor, with up to four loading ahead: the sides already loaded, and the rest through `DiffClient`. It drops each file's text once its rows are searched, and never adds it to the model's loaded text.
- It scans each line row with `NSString` case-insensitive search, on a string made straight from the line's bytes inside an autorelease pool, so ranges are UTF-16 offsets, as the view draws them: a change row on each of its sides, and a context row once, on its new side. A second pass, in the same task, counts the matches each collapsed row hides, after the matches on screen are shown, because hidden lines are most of a typical file and counting them took four times as long.
- On 100 files of 3.9 MB of random text with one line changed in each, in Debug, the footprint went from 247 MB to a peak of 546 MB over both passes, against 949 MB when a search held every side at once. Afterwards it stayed near 520 MB: the content cache, bounded at 128 MB, grew by 57 MB, and the rest was freed large allocations that malloc keeps for reuse and returns under memory pressure. `malloc_zone_pressure_relief` did not return them, so the search does not call it.
- Matches are a sorted array of row, side, and range. The view finds a row's matches by binary search, and they join the row's text marks, so a row redraws only when its marks change.
- Typing waits 120 ms on the injected clock before searching. A new query cancels the search running.
- When the document changes, the matches move to the rows that now show their lines before the view draws, so none is drawn on another row. A match in a file side whose blob changed is dropped until the new search, which starts at once. The current match is kept by file path, side, line, and position.
- Only files that changed are searched again: new files, and text files whose blobs or rows differ. The others keep their matches, and their hidden counts move by the file's row offset. A search still in flight when the document changes adds the files it had yet to finish, and a search that hit the match cap starts over. The hidden pass reads only new sides, since it counts there.
- On `edits:100000` in Release, a reveal with a search on, which changes one file, took 18 to 21 ms at p50 and 23 ms at worst until both passes were done, against 235 to 241 ms for the whole diff, which every refresh and reveal searched before.
- Matches are outlined in an amber colour with 3:1 contrast against every line background, and the current match is also filled. The fills are in the highlighter's theme, so every syntax colour is checked against them.
- On 100,020 diff lines (`edits:100000`), in Release at a load average of 10 to 14, the matches on screen arrived 60 to 61 ms after the typing pause, and the hidden counts by 230 to 238 ms. A query stopping at the 50,000-match cap showed its matches in 27 to 35 ms, and counted hidden ones by 300 to 305 ms. Fast scrolling with every match marked missed 4 to 10 frames of 600, p95 6.9 to 7.1 ms, against 3 to 24 with no search in the same runs.

The colours are four fixed palettes: light, dark, and an increased-contrast variant of each.

- Text, syntax colours, and the added and removed line backgrounds come from the highlighter's theme, `HighlightTheme.standard`, which checks every syntax colour against those backgrounds.
- The diff adds its own gutters, marks, filler, collapsed rows, and headers. Line numbers and marks reach 4.5:1 on each background they are drawn on, and 7:1 with increased contrast. A test checks every pair.
- High-contrast appearances cannot be created by name, so the view also reads the system's Increase Contrast setting.
- Selection and the cursor use the system accent colour, and turn grey when the view is not focused.
- Filler is striped as well as tinted, so it differs from an empty line by more than colour.

### Text size

The code is `DiffFont`, `DiffMetrics`, and `DiffDocumentView.setFont(_:)` (see [user experience](ux.md#text-size)).

- `DiffFont` is a fixed-pitch family, or none for SF Mono, and a size. It is kept in user defaults as `DiffFontFamily` and `DiffFontSize`. `DiffView` reads both with `@AppStorage`, so every window follows a change. Only views, the View menu, and the development driver's `font:` step write them.
- `DiffMetrics` derives every measure from the font: the line height is the font's ascent, descent, and leading plus 5 points at 12 points and as much in proportion at other sizes, the mark column is 1.6 characters and at least 16 points, and a file header is the path's line plus 18 points and at least 34. At 12 points these are the sizes the view had before, and a test checks them.
- A family that is not installed, or not fixed-pitch, falls back to SF Mono. The family list for Settings comes from Core Text's monospace trait, off the main actor.
- Changing the font gives the renderer the new metrics, which drops its typeset lines and drawn numbers, and every row forgets what it drew, because bitmaps are keyed by what they show and not by the font. The document is then laid out again as a reload is, anchored on the cursor or on the row at the reading line, measured below the sticky header as tall as it was before the change. The cursor counts as on screen when its row is, though the threads below it, such as an open composer, run past the bottom.
- Hosted threads take their new heights a moment after the change. Until the reader scrolls or moves the cursor, or the document changes, the view holds the anchored row at its distance below the reading line as they grow, above or below it.
- Threads and the composer take `commentTextScale`, the size over 12 points, from the environment. The window sets it from the same default on each hosted thread and composer, and on a thread opened in the inspector. The inspector's list keeps the system's size, badges included. Their fixed point sizes are multiplied by it, as is the comment field's font.
- SwiftUI does not rebuild a `Commands` body between key presses, so a disabled state there goes stale. Bigger, Smaller, and Actual Size therefore stay enabled, read the stored size when chosen, and beep at a limit.
- A menu shortcut of ⌘+ matches only ⌘⇧= on a US layout, so a local event monitor takes ⌘= as Bigger too.
- `-DiffFontSize 24` on the command line, with `-DiffractionBenchmark`, measures another size without saving it.

Benchmark runs on 2026-11-17 measured three sizes on `edits:100000` (100,020 diff lines, 105,595 rows), in Release, on the M4 Max, alternating sizes, two runs each at one-minute load averages of 7 to 25.

| `edits:100000` | 12 points | 20 points | 32 points |
|---|---|---|---|
| Visible text and colours ready | 95 to 115 ms | 88 to 90 ms | 101 to 107 ms |
| Slow scroll p50 / p95, frames over budget (of 600) | 2.4 to 2.8 / 5.0 to 5.1 ms, 3 to 4 | 2.2 to 2.5 / 4.3 to 5.5 ms, 0 to 7 | 1.4 to 2.1 / 5.9 to 6.3 ms, 5 to 15 |
| Fast scroll p50 / p95, frames over budget | 3.9 to 4.7 / 6.6 to 6.9 ms, 2 to 3 | 4.0 to 4.3 / 6.9 to 8.3 ms, 5 to 30 | 4.0 to 4.2 / 7.2 to 7.7 ms, 5 to 22 |
| Horizontal fling p50, frames over budget | 0.3 ms, 0 to 3 | 0.9 to 1.0 ms, 0 to 1 | 0.7 to 0.8 ms, 0 |
| Jump, three frames, p50 | 22 to 23 ms | 23 ms | 19 to 25 ms |
| Memory after scrolling | 149 to 151 MB | 147 to 153 MB | 153 to 157 MB |

- These runs had 5 points between lines at every size. The spacing now grows with the size, so at 32 points each line is 8 points taller and fewer rows are on screen.
- The scroll steps are in points, so at a larger size each frame brings in fewer, wider rows. p95 stayed under the 8.3 ms budget at every size, and the frames over budget at 20 and 32 points stay within what one size varied from run to run before (see the tables above).
- Two more runs of 12 and 32 points, at load averages of 35 to 76, missed 14 to 95 and 17 to 280 frames of fast scrolling, with three-frame jumps of 42 to 91 ms at both sizes. Load dominated them, and they need a rerun on a quiet machine.
- The long-lines sample misses more on horizontal flings at 32 points, 301 frames of 600 against 165 at 12, because more of its lines are wider than the 4,096 points a bitmap holds whole. That is the open question on [horizontal flings](#open-questions).

### Comment policy

- A `DiffViewModel` has a `CommentPolicy`: everything, the new side only with a reason for removed lines, or nothing with a reason. `c`, a click on a line number, and the gutter's `+` resolve through it, so they agree.
- On the new side only, a request on the old side of unchanged lines becomes one on their new side. A range that includes a removed line is refused as a whole.
- The new-side policy also names files that cannot take comments at all, each with its reason. The changes since name every file the review's diff does not show, worked out on each comparison, and those files' headers have no comment button.
- A refused request tells the view, which shows the reason in a transient popover at the line and posts it to VoiceOver. The gutter's button on such a line is a dimmed `nosign` whose tooltip is the reason.

### The toolbar's search field

- The search field is `DiffSearchField`, an `NSSearchField` in a toolbar item of the window's own, not `.searchable`. The system always places a `.searchable` item last among the trailing items, ignoring `DefaultToolbarItem` order, so with the inspector open it sat over the inspector, apart from the diff (issue #34). Moving `.searchable` to the window root, and giving the inspector its own toolbar item, were tried and changed nothing or made it worse.
- Typing sets the window's search text, Return goes to the next match and gives the keys back to the diff, and Escape or the clear button ends the search. ⌘F and `/` count a request in `searchFocusRequests`, and the field answers each new one by becoming first responder, one turn of the main queue after it joins a window, since the find bar's field is made by the request itself. Counting, rather than setting a flag, answers a request even when the window still thinks the field has the keys. A field that cannot take them clears `isSearchFieldFocused`.
- The window measures its width. Below 1,250 points the toolbar item is a magnifying glass, and the field is in the find bar, which shows while the field is asked for even before anything is typed. 1,250 points fits the field beside the session button and Send to Agent with the sidebar shown. Both keep one width, so the threshold holds for any session name.

### Views outside a window

Issue #62 was a hang: turning on Changes Since removed the review's diff from the window while its document view stayed alive, and re-anchoring loaded every changed file's text through the review's model. Each file laid out the detached view for every row of the document, because a view outside any window has an unbounded visible rect.

- `tilingRect` is the scroll view's clip bounds, and empty outside a window or a scroll view. It never falls back to `visibleRect`.
- A document view that leaves its window lets go of its model and drops its row views and their pools. The model then tells it nothing, and it rebuilds from the model when it is shown again.
- A view shown with another model, such as the next commit's, lets go of the previous one.
- One tile lays out at most 2,000 rows, and logs a fault if it would lay out more, so a bug like this one draws part of the viewport rather than hanging.
- Work that reads every changed file, such as rule 5 of re-anchoring, reads through `DiffTextReader`, never through the model (see [agentic features](agentic-features.md#how-milestone-3-builds-it)).

What kept the view alive in the user's session was not reproduced. In driven runs on a locked screen, with comments placed, an accessibility client walking the window, and reviews of 400 and 1,500 files, the review's view was freed within a second of the switch.

### Wrapped lines

Issue #44 asked for wrapping behind a setting, off by default. **View › Wrap Lines** (⌥⌘L) and Settings › General set it for every window.

- `LineWrapper` breaks a line by columns of the monospaced font: one column a character, two for a wide East Asian character or most emoji, and a tab to the next stop of four from the start of its visual line. It runs on the line's UTF-8 bytes for ASCII, and on grapheme clusters otherwise, so a break never splits a cluster.
- A line breaks after its last space or tab that fits, or in the middle of a word too long for a line. Spaces at a break may run past the edge, so a continuation never starts with the space that broke it.
- Continuation lines line up after the line's leading whitespace, up to half the width.
- The result, `WrappedLine`, is the UTF-16 offset where each visual line starts and the indent. Row heights, drawing, marks, the selection, and hit-testing all use it, so they never disagree.
- A row is as tall as its taller side's visual lines; unified, as its one drawn side's. `RowLayout.setLineCounts` gives line rows their heights and recomputes the tops. Rows whose text has not arrived count one line until it does.
- The counts come from a `WrapSource`, a `Sendable` snapshot of the rows and the text each side draws, including a previous version shown while the new one loads.
  - A document of up to 4,000 rows and 256 KB of text is counted at once.
  - A longer one has the rows near the viewport counted at once, and the rest off the main actor. The rest is laid out when it lands, with the row being read held in place. A file whose text arrives meanwhile is counted again then.
- Resizing the window, or the inspector, wraps again when a side's columns change. The text's arrival recounts its file. A newer recount cancels an older one, which stops at the next row.
- Each visual line is its own Core Text line, typeset when it is first drawn or hit-tested. A wrapped row's text is one bitmap up to one tile, 1,024 points, tall. A taller row, such as a long minified line, is drawn in tiles, each when it comes within half a tile of the viewport. Scrolling draws one small tile at a time.
- The typesetting cache bounds the visual lines apart from the text. A colour-highlighted Core Text line takes about 90 bytes a UTF-16 unit, against 2 for the text, so the cache keeps at most about 500,000 units of them, near 45 MB, and then drops them all and keeps the text. A line that fits its column has one Core Text line, the same one it has unwrapped, and a longer one is not typeset whole while it is only drawn wrapped.
- The gutter's bitmap is one line tall, on the first visual line, and its colour fills the rest of the row. Filler taller than a tile repeats one striped bitmap a tile tall, and beside a row taller than 4,096 points it is a plain fill.
- Wrapped text does not scroll sideways. Stepping to a search match scrolls to the match's visual line, not to its row's top.

Measured on 2026-11-18, Release, at 12 points, with 1-minute load averages of 4 to 14 from other work on the machine, two alternating runs each. Busy time per frame, in ms, against an 8.3 ms budget over 600 frames:

| Sample | Wrap | Slow scroll p50 / p95, over | Fast scroll p50 / p95, over | Horizontal fling over | Resize, main thread p50 | Resize, until every row is counted p50 |
|---|---|---|---|---|---|---|
| `synthetic:100000` | Off | 1.9–2.4 / 3.3–4.8, 0–1 | 4.5–4.9 / 6.9–7.9, 5–23 | 0 | 3.8 | 3.8 |
| `synthetic:100000` | On | 2.2–3.4 / 4.1–6.1, 1–3 | 4.8–4.9 / 6.8–7.3, 11–14 | 0 | 8.1 | 23.5–25.3 |
| `long` | Off | 4.0–4.1 / 7.7–8.4, 12–32 | 7.0 / 9.1–10.2, 73–90 | 150–154 | 5.2–5.4 | 5.2–5.4 |
| `long` | On | 0.5–0.7 / 1.1, 12 | 0.3 / 20.5–20.6, 77 | 0 | 1.5 | 47.4–47.7 |

- With wrapping on, the 100,000-line sample scrolls within the budget as it does off. A resize costs about 8 ms on the main thread, counting the rows near the viewport and drawing them, and the rest are counted off it within about 25 ms.
- The long-lines sample no longer flings sideways, and its slow scroll stays far inside the budget. Fast scrolling still misses about as many frames as unwrapped, now in bursts, when a tile of a very tall row is drawn: about 20 ms each. Smaller tiles, or drawing them off the main thread, are the next steps.
- Switching layouts with the long sample wrapped costs about 34 ms on the main thread, against 4 ms unwrapped, mostly drawing the new tiles of the rows on screen. A random jump costs 33–37 ms over three frames, against 23–24 unwrapped.

Issue #55 lowered the height a wrapped row is drawn whole at to one tile, drew tiles half a tile ahead instead of a whole one, shared one bitmap between tall filler's tiles, and bounded the visual lines kept. Measured on 2026-12-03 on the long-lines sample, wrapped, Release, seven runs before and two after at each size, at 1-minute load averages of 4 to 31, on a 1x display. On a Retina display bitmaps take four times the memory, and tiles take longer to draw:

| Text size | Version | Fast scroll p99, ms | Longest frame, ms | Frames over budget, of 600 | Memory at the end, MB |
|---|---|---|---|---|---|
| 9 points | Before | 51–61 | 56–79 | 42–44 | 460–607 |
| 9 points | After | 21–23 | 30–38 | 84–88 | 125–128 |
| 12 points | Before | 22–40 | 41–88 | 46–78 | 330–355 |
| 12 points | After | 21–22 | 31 | 88–89 | 162–166 |

- More frames miss the budget than before, because the same drawing is spread over more, shorter frames.

### Pane and toolbar sizes

A window whose size limits change during its own constraint pass can loop until AppKit aborts, which is how issue #47's crash ended.
- Each pane's hosting view reports its content's smallest and largest size to the split view, and a change relayouts the whole window. Every pane now reports none of its own (`paneSizeFromColumnOnly`), so its column's width settings are its only limits. Before, typing in the sidebar's filter changed the sidebar's smallest width on every keystroke, through the type filter's fixed-size menu, which also grew with the chosen types.
- Neighbouring toolbar items share one glass capsule unless an item hides its shared background with `sharedBackgroundVisibility(.hidden)`. The session button and Send to Agent do, so the groups stay the same in every state. Without it, a disabled Send joined the inspector toggle's capsule.
- The toolbar draws a bordered button's bezel and tint in the item's shared background, so `.borderedProminent` in an item that hides it shows a bare label (issue #57). `.glassProminent` draws its own tinted glass, but gives a `Menu` none. Send to Agent and its ▾ are plain buttons in one capsule that draws its own glass and tint (`ReviewActionsCapsule`).
- Send to Agent and Approve are one button whose capsule's tint changes, not two buttons. Swapping the view made the toolbar add a new item beside the old one's space after a send, which pushed the inspector toggle past the edge of a 1,500-point window. `ToolbarSpacer` cannot separate them: on macOS 26 SwiftUI places every spacer at the leading end, beside the sidebar toggle, whatever its sizing or placement. The `toolbar:` and `views:` driver steps show which items share a platter, even while the screen is locked.
- Toolbar items keep one width whatever they say: the session button by drawing the name over a hidden "Any Session Here", and Send to Agent and Approve by reserving both labels.

## Image diff

The image diff is in `Sources/DiffViewer/Image`, and the window shows it in place of the diff (see [user experience](ux.md#image-diff)).

- A binary or too-large file is an image when its extension is one of PNG, JPEG, HEIC, GIF, or TIFF (`DiffFile.imageFormat`).
- `DiffClient.imageBytes` loads one side: the blob with `cat-file`, or for the working tree's new side, the file, which must still hash to the blob the document listed. A file changed since then says so, and the next refresh shows it. Files over 256 MB are not loaded.
- ImageIO decodes off the main actor, with `CGImageSourceCreateThumbnailAtIndex`, which decodes only the pixels it returns. An image is drawn at most 4,096 pixels on its long side, so two sides hold at most about 128 MB; its size is still the file's.
- Both sides are redrawn into one working space chosen for the pair, with premultiplied alpha, so they compare pixel for pixel without losing a level.
  - Two sides in the same RGB space, nearly always the case for snapshots, stay in it at 8 bits, which keeps every level.
  - Greyscale goes into sRGB when all 256 of its greys stay apart there. Gamma 2.2 grey, which grey PNGs decode as, does. Linear grey keeps only 183, so it goes into half floats. The app checks each grey space with a 256-level ramp rather than a list of names.
  - Anything else, such as sRGB against Display P3, or a side with more than 8 bits a channel, goes into extended sRGB in half floats. That keeps all 256 levels of every channel of both sRGB and Display P3, measured on ramps.
  - Display P3 does not: at 8 bits it merged up to 40 of sRGB's 256 levels in a saturated colour, and even at 16 bits or in floats it merged some. Two snapshots one level apart would then decode the same.
- The window holds one image pair at a time. A refresh reloads a side only when its blob changed, and keeps the reader's zoom. An image opened from the changes since a round follows each comparison, as one from the review's diff follows each refresh.
- The canvas is AppKit: a magnifying `NSScrollView` per side, whose document is as large as the larger image, with the image and a checkerboard as layers. Zoomed in, the image layer magnifies with the nearest filter. Two-Up's panes copy each other's magnification and scroll origin when either moves.
- An image takes only file comments; it has no lines.

### Comparing

`ImageComparer` compares the two decoded sides off the main actor, once both have loaded. Two-Up and One-Up show the sides before it finishes.

- **The grid:** both sides are drawn top left onto one grid, the larger of their sizes, at the files' own pixels.
  - When a side was downsampled for display, the model keeps both files' bytes until the comparison is done, and the comparer decodes both at full size, with their orientation, to compare. The downsampled images are still what is shown.
  - Full size is used when both sides together take at most 512 MB decoded (`ImageComparer.fullSizeBudget`), 4 bytes a pixel or 8 past 8 bits a channel. Two 8-bit 9,000 × 6,000 images take 432 MB. The full-size images are released when the comparison ends.
  - A larger pair is compared at the scale it is shown at, the smaller of the two sides' scales. A small change can be averaged away there, as one pixel up 1 level in a 10,000-pixel-wide image was before full size was added. Its counts are scaled to the files' pixels and approximate, and the summary says "No change found at reduced size" rather than "No pixels changed".
- **Bands:** it draws 256 rows of each side at a time into bitmaps in the working space and compares them, so only a band of each is unpacked. It checks for cancellation between bands.
  - Where both sides cover a row, it first compares the row's memory with `memcmp`, since identical bytes are identical pixels, and walks pixel by pixel only through rows that differ. That took the 9,000 × 6,000 poster from about 22 seconds to about 3 in a Debug build.
  - The changed pixels go into a one-byte-per-pixel grey mask at the shown size. A changed pixel marks the shown pixel it falls in, so even one stays visible in Difference. At 4,096 × 4,096 the mask is 16 MB, and a band is 8 MB a side in half floats.
- **Changed pixels:** a pixel has changed when any channel, alpha included, differs by more than the tolerance, or only one side covers it. Pixels neither side covers are not counted.
- **Tolerance:**
  - 0 levels for lossless pairs in one space, so a one-level change shows.
  - 3 levels when either side is JPEG or HEIC, whose re-encoding moves most pixels by 1 or 2. The summary names which.
  - 3 levels when the sides were in different colour spaces. An 8-bit sRGB colour stored as 8-bit Display P3 comes back within 1 level for 82% of colours and within 3 for 97%, on a lattice of 4,096. A few dark, saturated ones move up to 7, and still show as changed.
  - In half floats, a difference must pass the tolerance by half a level.
- **16-bit sources:** half floats keep about 11 bits a channel, so a 16-bit image's smallest differences can round away. The summary says so.
- **Difference's image:** Core Image composes it once, off the main actor: both sides placed on the grid, new over old, desaturated with `CIColorControls` and dimmed to 35% alpha with `CIColorMatrix`, then `CIBlendWithMask` puts red wherever the mask is white. It is 8-bit sRGB with a clear background, so the canvas shows through in light and dark. The mask is freed once it is drawn. One shared `CIContext` draws every comparison, and clears its caches after each, which would otherwise hold the size of both sides until the next.
- **The box:** Difference draws a `CAShapeLayer` around the changed pixels, outset two screen points, with lines one and a half screen points wide at any zoom.
- **Split:** two image layers, old and new, each with a mask layer: old's covers left of the divider and new's right of it. Moving the divider moves the masks, with no redrawing. The divider is a layer one screen point wide. Its place is a fraction of the larger image's width, kept in the model. The document tracks a drag in its mouse-down until the button comes up.
- **Memory:** a pair holds two decoded sides and Difference's image, at most 4,096 pixels on a side each, and the window holds one pair.
  - Two-Up's second pane, hidden in the other modes, lets go of its image.
  - Fit and Actual Size reach the open image through the window's model. SwiftUI keeps a keyboard shortcut's first action, and when that action held the image's model, the first image's pair stayed alive while later ones showed.
  - Measured with `footprint` in a Debug build on the 9,000 × 6,000 poster: the app went from 65 MB to a peak of 606 MB while it compared at full size, and settled at about 320 MB with the poster in Difference. Opening a small image then brought the CG raster, Core Image, and Core Animation memory back under 2 MB each.

## Inline threads

A follow-up spike on 2026-11-14 tested comment threads inside the custom view.
The full findings are in `nsillik-tmp/spikes/diff-view/THREADS-FINDINGS.md`.

Inline threads are SwiftUI, hosted through one `NSHostingView` wrapper, and the inspector shares the same view.

| Thread built with | Resizes with a visible glitch | Longest glitch |
|---|---|---|
| AppKit | 0 of 480 | None |
| SwiftUI with the wrapper's workarounds | 20 of 480 | 6 ms |
| SwiftUI hosted plainly | 117 of 480 | 86 ms |

- Plain hosting is not acceptable, because rows move a frame before SwiftUI draws the new layout.
- The wrapper moves rows from inside the hosting view's layout pass, pins content to the top, lays out twice when resized, and clears `safeAreaRegions`.
- The remaining glitches all occur when a reply arrives, and each lasts under one frame at 120 Hz.
- Focus, text, and selection survived growth, scrolling away, live refresh, and twenty threads, in every run.
- SwiftUI costs about 3.5 ms more per resize and about 0.4 MB more per thread than AppKit.
- Thread views are not recycled when off screen, which is why focus survives.
- The workarounds rely on observed, undocumented timing of `NSHostingView`. AppKit threads are the fallback if that timing changes.

The 240 MB jump from the first spike is explained.

- It is a transient of 28 GPU buffers of 8 MiB each, not a per-comment cost.
- It appears while a text view that draws its own background is on screen in the scroll view and content moves.
- It is released about one second after movement stops.
- Setting `drawsBackground = false` on the text view removes it. The SwiftUI composer does not trigger it.
- A comment's real cost is 1 to 3 MB.

The spike used synthetic input, not real key events, and did not test accessibility, animation, or more than twenty threads.

### How milestone 2 builds it

- The diff view knows nothing about reviews. Its model takes a list of `InlineAttachment`s, each an id and a place: below a line on one side, below a file's header, or above the first file. A provider the window supplies makes their views.
- `HostedAttachmentView` in `Sources/DiffViewer/Attachments` is the spike's wrapper, with all five workarounds.
- `RowLayout` keeps extra space below rows, and above the first row, in its prefix sum. A row's own height is unchanged, so navigation, selection, and refresh mapping still count rows. A point in a row's extra space belongs to that row.
- An attachment grows by moving only the rows after it. One that grows above the viewport scrolls the view by the same amount, so the reader's place holds when an agent's reply arrives above it.
- A line hidden in a collapsed region places its thread below that collapsed row. A file that is not in the document hides its threads. Forcing the region open is still not built.
- Each file side with threads is scanned once per change to find their rows, rather than once per thread.
- Line threads sit under their side's column. File and review threads span the width.
- Attachment views are never recycled. A view whose attachment stays in the list is kept, so focus and text survive.
- The comment field is an `NSTextView`, not a SwiftUI `TextField`, so Return adds a line, Command-Return saves, and Escape closes. It never draws its own background, so the 240 MB transient does not occur.
- The window's `WindowReviewModel` observes its comparison's review with a GRDB `ValueObservation` through the store, rather than `@FetchAll`, because each change must also move views in the AppKit diff view. The app does not set SQLiteData's `defaultDatabase`.
- Threads appear to VoiceOver as groups after their row, labelled with their id and place.
- The document view's background shows around threads, so it changes with the theme at once.
- A thread's VoiceOver label is worked out when asked, so it follows the thread's anchor.
- With the screen locked, the inspector's slide-in animation does not run, so the development driver renders it alone with `snap-inspector:`.
- `Repository.pinnedBase` makes working-tree and staged comparisons resolve to a review's base instead of HEAD, for documents and the refresher alike (see [agentic features](agentic-features.md#the-pinned-base-as-milestone-2-builds-it)).

## Row identity and live refresh

A spike on 2026-11-15 built the matching that live refresh and comment re-anchoring both need.
The full findings are in `nsillik-tmp/spikes/row-identity/FINDINGS.md`.

- A row is identified by the old-side and new-side lines it shows, not by its index.
- For each side of each file, a line map says where every line of the previous version went.
- The line map is an in-process patience diff that ignores whitespace. It agreed with git's own diff on 99.92% of lines.
- The old side needs no diff, because a review pins its base. Only changed files on the new side are diffed, about 2.4 per refresh on real history.
- The new side is rebuilt from the base plus the patch, not read from disk. The mapping therefore always matches what git compared, even if the agent writes mid-diff.
- Comment re-anchoring uses the same line map (see [agentic features](agentic-features.md)).

| Test | Result |
|---|---|
| Row identity on 176 real refreshes, 254,000 rows | 0 rows wrongly kept, 0 duplicate identities |
| End-to-end refresh at 1,200 diff lines | 24 ms median |
| End-to-end refresh at 7,200 diff lines | 43 ms median |
| End-to-end refresh at 101,000 diff lines | 96 ms median |
| View demo over 19 real refreshes | Reader's place kept with no drift, composer focus kept |

- Running git is 75 to 90% of a refresh. The mapping takes about 1 ms.
- Only applying the result runs on the main thread, at 1 ms for 7,200 lines and 8 ms for 101,000.
- Syntax highlighting is not in these figures and arrives after the refresh.

Refreshes are scheduled as follows.

- One refresh job runs at a time.
- Events during a job set a flag, and one follow-up job starts when the result is applied.
- The delay is timed from the first event of a burst, not the last. A trailing debounce starves the view while an agent writes continuously.
- A new event never cancels a running job, for the same reason.
- Each mapping carries the generation of the document it was built from, and a stale mapping is never applied.

The spike used tracked files only, and did not test a base that moves, binaries, submodules, unified layout, or macOS 26.

The Git module ports the spike's line maps and row matching, and checks the spike's invariants on every refresh in its tests.

- The tests replay this repository's own history as working-tree states.
- An opt-in test replays the spike's swift-syntax sequences. On 2026-11-15 it ran 89 refreshes over 170,547 rows with 0 failures.
- Untracked files are covered, with their previous version taken from the content cache.

## Syntax highlighting

A spike on 2026-11-15 chose the Tree-sitter setup.
The full findings are in `nsillik-tmp/spikes/tree-sitter/FINDINGS.md`.

- Highlighting is first-party Swift in its own module, which the diff viewer depends on: a wrapper of about 1,350 lines over Tree-sitter's C API.
- The module is separate from the diff viewer so it can stay nonisolated, because it runs on worker threads.
- Tree-sitter core 0.27.2 is vendored as C source and pinned exactly. Minor versions of the core are not interchangeable.
- Each grammar's generated C is vendored into one local package of C targets, compiled with warnings off.
- A vendoring script copies the grammars, applies local patches, and assembles the query files into one resource folder.
- Adding a language is a script entry, a file-extension mapping, and its query files.
- The package is `Packages/Grammars`, and `scripts/vendor-grammars.py` generates it from the pins in its `grammars.json` (see its `README.md`).
- The script writes the query files into `Sources/Highlighting/Queries`, because the queries depend on which predicates the highlighter evaluates.
- Each source is pinned by commit, its tag is checked against the commit, and a release archive is pinned by SHA-256.
- The vendored sources are committed, so a clean clone builds offline and the pinned code is reviewable.
- They cost about 130 MB of checkout and about 7 MB of compressed history.
- `--check` regenerates the package and fails if the committed files differ.
- A patch that stops applying, or that upstream already contains, stops the script.
- Query files are concatenated from the most general to the most specific, such as JavaScript before TypeScript, because the last matching pattern wins.
- The script also writes `Packages/Grammars/Acknowledgements.md`, the licence notices the app must ship.
- A licence file inside a vendored folder that the manifest does not list stops the script. Core's ICU licence is listed this way.
- The script removes inherited `GIT_*` variables before running git, so it is safe to run from a git hook.
- SwiftTreeSitter was rejected: it is pinned to core 0.25, has no cancellation, and was 1.7 to 2.6 times slower on the same files.

The v1 language list has 27 grammars, at about 22 MB per architecture.

| Group | Languages |
|---|---|
| Apple and systems | Swift, C, C++, Rust, Go |
| Web | TypeScript, TSX, JavaScript, HTML, CSS, JSDoc, regex |
| Scripting and JVM | Python, Ruby, Lua, shell, Java, Kotlin |
| Data and config | JSON, YAML, TOML, XML, Dockerfile, Makefile |
| Text | Markdown (block and inline), diff |

- SQL, C#, Objective-C, and PHP are deferred on size. SCSS is dropped because its grammar is unmaintained.
- A file's language comes from its name, then its extension, then a shebang. Unsupported files are shown uncoloured.

| Measure | Result |
|---|---|
| A 2,800-line Swift file | 15 ms |
| A 53,000-line TypeScript file | 406 ms |
| Both versions of 50 changed files, 12 workers | 61 ms |
| Both versions of 500 changed files, 12 workers | 187 ms |
| Colour lookup for one line | Under 10 ns |

The component works as follows.

- A pool of workers, one per performance core, highlights visible files first, then nearby files, then the rest.
- The output for a file is an immutable value holding colour runs per line, which the view reads as rows are drawn.
- A row drawn before its colours arrive is drawn uncoloured, then redrawn.
- Results are cached by blob id and language. Working-tree new sides use the blob id git reports, and untracked files are hashed in process.
- Syntax trees are discarded after highlighting, because a tree costs 17 to 72 times the size of its text.
- Every refresh reparses changed files in full. Incremental reparsing saves under a millisecond on a typical file.
- Each file has a time limit of one second of CPU time, after which it is shown uncoloured. Several grammars take tens of seconds on hostile input. The file's header then says so, as "new side uncoloured, too slow", and the answer is final for that version.

Grammar code is C that runs in the app's process on untrusted input.

- The YAML grammar wrote past a buffer on deeply nested input and crashed the process. The vendoring script patches it, and the bug is open upstream as tree-sitter-yaml issue 48.
- Assertions stay on in grammar targets, because a crash is better than silent memory corruption.
- Grammar targets compile with `-UNDEBUG`, and a check file in each target stops the build if `NDEBUG` is defined anyway.
- Grammars must be fuzzed before the app is distributed to other people.
- The Swift grammar reported parse errors on 24% of files in `swift-syntax`, which uses keywords as names far more than app code does.

The spike ran on macOS 27 on a machine shared with other spikes, and did not draw colours in the real diff view or review each language's output by eye.

### Implementation

The module is in `Sources/Highlighting`, and the live `HighlightClient` uses it.

- The wrapper evaluates `#eq?`, `#match?`, `#any-of?`, their `not-` and `any-` forms, and `#set!`.
- Other predicates pass. Only `#is-not?` and `#offset!` appear in the vendored queries, and a test fails if a new one does.
- A `#match?` regex that does not compile disables its pattern, so a bad regex never over-colours.
- An injection excludes only the named children of its content node, because the Markdown block grammar gives `inline` nodes anonymous children such as `*`.
- For one node captured by several patterns, the last pattern wins, as in tree-sitter-highlight 0.27.
- Injections nest at most three deep, such as Markdown, then a fenced JavaScript block, then a JSDoc comment.
- The time limit counts the worker thread's CPU time, read with `CLOCK_THREAD_CPUTIME_ID`. A file is highlighted synchronously on one thread, so that clock covers exactly its work.
- Parsing and queries check the limit and `Task.isCancelled` from Tree-sitter's progress callbacks. Flattening and splitting into lines do not.
- Core's query cursor did not count its walks over invisible ancestors and later siblings toward its progress check, so a 1-second limit overshot by up to 550 ms on deeply nested input. A local patch to core counts them, and the limit now holds to within a few milliseconds. The bug is open upstream as tree-sitter issue 6066.
- The highlighter needs valid UTF-8, which `FileContent(id:decoding:)` guarantees. Debug builds check it.
- An injection whose ranges Tree-sitter rejects is skipped, rather than parsing the whole file in the injected language.
- The pool takes requests in the order given, so the caller's order is the priority order.
- Requests with the same key are highlighted once, and each gets the result.
- The live client caches every result by key, least recently used out, up to 256 MB of runs. Cached results are yielded first.
- Timed-out results are cached too. The limit counts CPU time, so the same file times out again however busy the machine is.

Workers run on their own threads, not on Swift's cooperative pool.

- A worker holds its thread for up to a second per file without suspending.
- On the cooperative pool, two streams at default width held every `.userInitiated` cooperative thread, and an unrelated `.userInitiated` task waited 23.9 seconds.
- Workers therefore run on `HighlightExecutor`, a task executor with one thread per performance core, shared by every call.
- However many streams run, highlighting never uses more threads than that, and never a cooperative thread.
- Workers yield after each file, so streams that run at once take turns.
- A test checks that `.userInitiated` tasks start promptly while two streams run.
- TypeScript's `((identifier) @type (#match? @type "^[A-Z]"))` comes last and would colour constants, values, and functions as types. A local query, `Packages/Grammars/LocalQueries/typescript/highlights.scm`, repeats JavaScript's two capitalisation rules after it, and a test checks that TypeScript then colours shared code as JavaScript does.

A benchmark in `HighlightingTests` reruns the spike's measurements on the spike's corpus (see `HighlightBenchmark.swift` for the command).
It ran on 2026-11-15 on an Apple M4 Max under macOS 27, with load averages of 12 to 49 from other agents.

| Measure | Spike | Module |
|---|---|---|
| Single files, one thread | 15 to 406 ms | 0.9 to 2.4 times the spike's time |
| Runs per file | | Identical, except TypeScript files after the local query |
| Both versions of 50 swift-syntax files, one worker | 527 ms | 587 to 1,435 ms |
| Both versions of 50 swift-syntax files, 12 workers | 61 ms | 94 to 442 ms |
| Both versions of 500 ruff files, 12 workers | 187 ms | 948 to 1,245 ms |
| Colour lookup for one line | 7.4 ns | 1.2 to 2.3 ns |

- Process CPU time per changeset stayed flat from 1 to 12 workers, so the workers do not contend. The wall-clock losses came from other processes.
- The figures should be retaken on a quiet machine.

### Theme

`HighlightTheme.standard` is the first theme, in the spirit of Xcode's default colours.

- It has one palette each for light, dark, and both with Increase Contrast.
- A palette maps a few base colours onto every `HighlightStyle`. Styles without a colour use the text colour.
- Every colour reaches 4.5:1 contrast, or 7:1 with Increase Contrast, the WCAG AA and AAA targets. Each colour has a little margin above its target.
- Contrast is checked against the text background, the added and removed line backgrounds, the added and removed word backgrounds, and the current search match's background the palette names. A test checks every pair.
- The diff view must keep its line tints at least as light as those backgrounds in light mode, or as dark in dark mode, or rerun the check.
- Xcode's dark comment colour reached only 3.96:1 against `#1E1E1E`, so the dark comment is lighter.
- Headings and strong text are also bold, and emphasis is italic, so colour never carries meaning alone.

## Diff model

The types, identity rules, and threading rules are in [diff model](diff-model.md).

- The model loads both full versions of each file, lazily, as files near the viewport.
- Committed versions come from `git cat-file`. Working-tree new sides are rebuilt from the base and the patch, and untracked files come from the file system.
- A document load reads base blobs through one long-lived `git cat-file --batch-command`, which needs git 2.36 or later.
- Tree-sitter highlights full files, not hunk text, so multi-line strings and comments colour correctly.
- Expanding context reads the same full files.
- Highlighting and word-level highlights run off the main thread, ahead of the viewport.

The parser and model must handle these cases:

- Binary files that are not images.
- Renames and copies.
- Mode changes.
- Symlinks.
- Submodules.
- Git LFS pointer files, shown by their content (see [Git LFS](#git-lfs)).
- Text that is not UTF-8.
- CRLF line endings.

## Running git

- Diff commands pin their output format: `--no-color --no-ext-diff --no-textconv --no-relative --src-prefix=a/ --dst-prefix=b/`.
- Path lists use `-z`.
- Plumbing commands (`diff-index`, `diff-tree`, `diff-files`) are preferred where they fit, because they ignore most porcelain config.
- Git processes are not waited on with `Process.waitUntilExit()`, which added about 135 ms to every call in a spike on macOS 27. The module reads output to the end and then reaps the child.
- Diff commands also pass `--full-index`, so each file's blob ids are complete.
- Every git call sets `GIT_OPTIONAL_LOCKS=0`. Without it, `git status` rewrites the index and can lock out the agent's `git add` or `git commit`.
- Porcelain `git diff` ignores `GIT_OPTIONAL_LOCKS`. With stat-dirty files it takes the index lock and rewrites the index, verified on git 2.54.
- Working-tree comparisons therefore use `diff-index`, which never writes the index.
- `diff-index --raw` reports a stat-dirty file as modified with a null object id. The sidebar's listing hashes such files with `hash-object`, which writes nothing, and drops them if unchanged.
- `diff-index -p` hashes stat-dirty files itself and leaves out unchanged ones, verified on git 2.54.
- Plumbing also ignores `diff.algorithm`, so the module reads it and passes `--diff-algorithm`.
- Plumbing ignores `diff.renames`, so the module reads it and passes `-M`, `-C`, or `--no-renames`.
- Every command that writes an index passes `-c core.hooksPath=/dev/null`, so a `post-index-change` hook never runs.
- With the repository as an alternate, a git command that writes an object the repository already has touches the repository's copy, to keep it from being pruned, so no command that writes objects runs with the repository as an alternate. Objects for reviews are written by the review store's own writer (issue #60).
- Working-tree comparisons replace the Git LFS process filter with a pointer-only filter. With the real filter, `diff-index -p` and `hash-object --path` write files into the repo's `.git/lfs`.
- The pointer-only filter is `diffraction lfs-pointer-filter`, a hidden mode of the CLI.
- The app points git at the CLI inside its own bundle, and the CLI points git at itself. No helper or interpreter is needed, and the code is signed with the app.
- Without the CLI, the LFS filter is replaced with one that fails, so git reports an error instead of writing.

### Git LFS

A file in Git LFS is a small pointer blob, so git diffs pointers. Diffraction shows the content they name instead (issue #71). The code is in `Sources/Git/Diff/LFSFiles.swift`.

- **Recognising one:** the loader rebuilds each side of a text file's patch from its context, removed, and added lines.
  - Each side counts as an LFS pointer only when its bytes hash to the blob git listed, so a partial hunk is never mistaken for one, and they parse: the version line, `oid sha256:` with 64 hex digits, `size`, any `ext-` lines, under 1,024 bytes.
  - The file must also be marked `filter=lfs`, by `check-attr`. Its content is then `.lfs(old:new:)`, classified by its extension: an image gets the image diff and is listed as an image.
  - A file the reader asked to see as text, through **Show Pointer Diff**, stays text, as a generated file does after Show Diff.
- **Reading content,** without running git-lfs, which downloads and writes into the repository. Every candidate is checked by size and SHA-256 before use, and nothing over 256 MB is read.
  - **The working tree's new side** is the file on disk. If the file is the pointer itself, because smudging was skipped, the content is looked up as below; any other file there changed since the diff was made, and says so.
  - **Other sides,** in order:
    - a review's copy, beside its object folder;
    - the local store, `<common git directory>/lfs/objects/<oid[0:2]>/<oid[2:4]>/<oid>`, or under `lfs.storage`, which is relative to the common git directory;
    - the working-tree file at the same path, if it happens to be that content, as for the code now in the changes since a round.
  - A linked worktree reads its repository's store, in the common git directory.
- **Not downloaded:** a side the stores do not have says it is in Git LFS but not downloaded, with its size, a short oid, and `git lfs pull --include=<path>` or `git lfs fetch` to run. The other side still shows; Difference and Split say there is nothing to compare.
- **Rounds:** a round's snapshot keeps the pointer as the blob, as git does. Each LFS image's content is copied into `lfs/objects` beside the review's object folder, by oid, one at a time and up to 256 MB each, from the same places. The changes since the round then show the reviewed image after the working file changes or the store is pruned. The snapshot of the code now, which the changes since a round make in a scratch folder, copies nothing.
- **Agents:** a file comment on an LFS file tells the agent what the file is, such as "A PNG image stored in Git LFS, 12 KB (sha256 a003639), was 10 KB (sha256 5f2c1e0).", in `show_review` and the CLI.
- A review's snapshot objects are written in process into the review's own folder, never by git, so no process that writes them can see the repository's objects. Reading a snapshot passes the review's folder as `GIT_OBJECT_DIRECTORY` and the repository's objects as `GIT_ALTERNATE_OBJECT_DIRECTORIES`, per command (see [agentic features](agentic-features.md#snapshots)).
- A `Repository` with `objectDirectories` applies those two variables to every command and `cat-file` the Git module runs for it: the first folder as `GIT_OBJECT_DIRECTORY`, the rest and then the repository's objects as alternates. That is how the changes since a round load.
- Alternates are separated by colons, so an entry whose path has a colon, or starts with a double quote, is written in double quotes with C escapes, as git reads it (issue #27).
- Every git call sets `GIT_NO_LAZY_FETCH=1`. Content missing from a partial clone is shown as not available locally, and is never fetched.
- Reading a split index updates the timestamp of its shared index file. This is accepted, because git offers no way to avoid it.
- Inherited variables that redirect git, such as `GIT_DIR` and `GIT_CONFIG_PARAMETERS`, are removed from its environment.
- "Respects the user's config" means credentials, `diff.algorithm`, rename settings, and `.gitattributes`. It does not extend to output format.
- File events are debounced: a refresh starts 30 ms after the first event of a burst.
- Lock files under `.git` are ignored; git renames each into place, which reports the final path.
- Events under `.git` are ignored, except `HEAD`, `refs/`, `packed-refs`, and `index`.
- In a linked worktree, `HEAD` and `index` come from the worktree's own git directory, and only `refs/` and `packed-refs` count in the shared common directory.
- Paths that git ignores do not trigger a refresh.
- `ls-files --others --directory` leaves out an untracked folder at the path of a deleted tracked file, because the index still names the file. For each deleted path that is now a folder, the loader runs `ls-files --others` under it, with the same limits as any untracked folder; a folder over them is collapsed with a trailing slash on its path, so it differs from the deleted file's (issue #24).
- A range's commits come from `git log --topo-order -z --max-count=500 base..head`, with `log.showSignature` off and a fixed format, then reversed so the oldest is first. A commit's diff loads as `.revision(id)`, against its first parent.
- Generated files are found with `git check-attr -z linguist-generated`, which writes nothing, with `--source=<head>` for a comparison that ends at a commit (git 2.40 and later; an older git falls back to the working tree's attributes), with as many paths per call as fit in 128 KB of arguments. Starting git is most of a call: on 2026-11-17, 200 paths took 8 ms and 5,330 paths 16 ms, so most loads need one call, and 5,000 changed files about 25 ms. A repository's `.gitattributes` can only hide a diff behind a click: the file stays listed and counted, and a file with line comments loads in full, in the window and for `show_review`, so no comment goes outdated because of a collapse. The window adds the paths of the review's line comments to `Repository.shownGeneratedPaths`, and reloads once if a comment arrives on a file that is collapsed.
- Event batches are merged and filtered one at a time with `git check-ignore`, which also asks about each path's directories.
- An ignored directory with no tracked files under it is remembered, so later events under it cost no git call. A change to a `.gitignore`, `info/exclude`, the index, or `HEAD` forgets them, because a file under an ignored directory can become tracked.
- More than 5,000 pending paths, or events FSEvents dropped, trigger a refresh without filtering.
- A repository that is moved or deleted stops its refresher with an error that says so.

### Finding tools

An app launched from Finder or the Dock gets a minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`).
`gh`, `claude`, and `codex` are usually outside it, for example in `/opt/homebrew/bin` or `~/.local/bin`.

- The app resolves `git`, `gh`, `claude`, and `codex` itself.
- It reads `PATH` from a login shell once, then probes known install locations.
- The user can override each path in settings.
- A missing tool shows an error that names the tool, not "no sessions" or "PR not found".
- Tool resolution is part of milestone 0.
- The app runs the login shell as an interactive login shell, so `PATH` set in `.zshrc` counts.
- The shell prints `PATH` between markers, because startup files can print text. It has five seconds.
- The CLI searches its own `PATH` instead, because it runs in the user's shell.

## MCP server

A spike on 2026-11-15 compared the official Swift MCP SDK with a hand-rolled server.
The full findings are in `nsillik-tmp/spikes/mcp-library/FINDINGS.md`.

The server is hand-rolled: about 280 lines of protocol code plus an 80-line JSON type.
Diffraction needs only tools over stdio, which is about six protocol methods.

| Case | Hand-rolled | SDK 0.12.1 |
|---|---|---|
| Six large responses while the client stops reading | 12 of 12 intact | 6 of 12, with 6 corrupt lines |
| An 8 MB message | Rejected at a 4 MB cap with an error | 20 seconds |
| A 64 MB line | Discarded in 0.02 s | 100% CPU for over 10 minutes |
| Idle CPU per minute | None | 120 to 240 ms |
| Ping round trip | 0.04 ms | 43 ms |
| Parent process killed | Exits in 0.17 s | Keeps running |
| Binary size, stripped | 317 KB | 2.4 MB |

- The SDK's latest release does not support protocol revision 2026-07-28, which Claude Code already speaks.
- The SDK's main branch crashes when its stdio is a socket pair, which is how Node-based clients spawn servers.
- The hand-rolled server worked with Claude Code and the MCP inspector.

The server must do these things, each learned in the spike.

- Cap an input line at 4 MB, reply with an error, and discard to the next newline.
- Serialise writes one frame at a time, finish partial writes, ignore SIGPIPE, and exit on a closed pipe.
- Register a request before reading the next line, so an immediate cancel is not lost.
- Exit when stdin closes, after answering calls in flight, and watch the parent process as well.
- Answer `server/discover` with "method not found" by default, so Claude Code falls back to `initialize`. Support for revision 2026-07-28 sits behind a switch.
- Commit each write as one transaction, because Claude Code stops servers with a signal and then kills them.

The decision should be revisited if Diffraction needs more than tools over stdio, or if an SDK release fixes these failures.

### How milestone 2 builds it

`MCPServer` in `Sources/AgentInterface` follows each rule above.

- The read loop blocks on a thread of its own, so an idle server uses no CPU. A line over 4 MB is answered with an error and discarded, whether it arrives in one read or many.
- A request's task is recorded in the same lock as it starts, before the next line is read, so a cancellation right behind it is never lost. A cancelled request gets no response.
- Frames are written one at a time under a lock, partial writes are finished, and a full pipe is waited on with `poll`. SIGPIPE is ignored, and a closed output ends the server.
- When input closes, calls in flight have two seconds to answer. The CLI's `ParentWatch` exits when the parent process does, even if stdin stays open: in a test it exited 5 ms after its parent was killed.
- `server/discover` is "method not found" unless `DIFFRACTION_MCP_MODERN=1`, which also turns on revision 2026-07-28's stateless requests.
- Results are text only, never `structuredContent`.
- Tests drive the server over pipes: the handshake, every error code, the line cap, duplicate ids, cancellation, closing input with a call in flight, and twelve concurrent 400 KB responses that must not interleave.

The spike did not test days of real uptime, two processes writing the database at once, or MCP clients other than Claude Code and the inspector.

## Build settings

- Swift 6 language mode with strict concurrency checking.
- Approachable concurrency settings are on.
- The app and diff viewer modules default to main-actor isolation. Git, the review store, and the CLI stay nonisolated.
- Warnings are treated as errors in first-party targets only, because Tree-sitter's C grammars produce warnings.
- Parsing, diffing, and highlighting run off the main thread using Swift concurrency.

## Cross-process changes

Several processes write the same database.

| Writer | Lifetime |
|---|---|
| The app | Long-lived. |
| CLI calls | Short-lived. |
| `diffraction mcp` | One per agent session, and can live for days across app updates. |

SQLite observation only sees writes made by the observing process.
The app therefore needs a signal when another process writes, or an agent's reply would not appear until the next reload.

- Every write goes through the review store module, which posts a system-wide notification after committing.
- The app listens for that notification and refreshes its observed queries.
- The app also rechecks when it becomes active, as a safety net.
- The database uses write-ahead logging and a busy timeout so two writers do not fail each other.
- Writes must use immediate transactions. A deferred transaction that upgrades to a write can fail with `SQLITE_BUSY` despite the busy timeout.

Schema changes follow these rules.

- Only the app runs migrations.
- Every process checks the schema version before writing.
- A process that finds a newer schema than it knows refuses to write.
- The CLI and MCP tools then return an error that asks for a restart of the agent session or an update.
- A process that finds an older schema than it knows also refuses, and asks the user to open Diffraction once. The CLI does not launch the app to migrate.

### How milestone 2 builds it

The code is in `Sources/ReviewStore/Store`.

- The database is `diffraction.sqlite` in `~/Library/Application Support/Diffraction/`. The `DIFFRACTION_STORE` variable names another folder, for development and tests. It moves only the review store, not the CLI's handoff tokens.
- `ReviewStore.open(role:)` opens it. The app role creates the folder with owner-only permissions and migrates. The client role, for the CLI and the MCP server, needs the database to exist already.
- Each migration ends by setting `PRAGMA user_version`. Every read and write checks it inside its transaction, so a server that lives for days notices an app update.
- GRDB 7, under SQLiteData, begins every write on a writable connection with `BEGIN IMMEDIATE`. A test checks that the write lock is held before the body runs.
- The busy timeout is five seconds. A test runs 40 writes at once from two connections, and none fails.
- The change signal is a Darwin notification, posted with `notify_post` after each commit. It needs no run loop, so a short-lived CLI call can post on its way out.
- The notification's name includes a hash of the database path, so a test or development store never wakes an app that uses another database.
- On the signal, the app calls GRDB's `Database.notifyChanges(in: .fullDatabase)` in a write, and every observed query fetches again. It does the same whenever it becomes active.
- The app hears its own writes too, which costs one extra fetch of each observed query.
- A test writes from a second connection and waits for the first connection's observed query to change. Without the signal, the query never changes.
- The app opens the store at launch, in the background through `ReviewStoreConnection`, because a pending migration can wait the whole busy timeout. The window does not wait for it.
- A failed open is logged and not kept. The app tries again whenever it becomes active, and every caller of the connection tries again too, so the store becomes available once a lock is released. Until then the diff viewer works without comments.
- A store's folder is resolved to its real path, so every process that names the same store through a symlink derives the same signal. A relative `DIFFRACTION_STORE` names the same folder only from the same working directory.
- Migration 1's checks give each comment scope exactly its own columns. A line comment needs its range, quoted lines, and file version.
- Migration 5 adds `viewedFiles`: one row per file marked viewed, keyed by common directory, worktree, comparison, and path, with the version marked. The version is both sides' blobs and modes, and for a file shown as a notice, what the notice says. A mark shows only while the file is at that version, so a change resets it with nothing to clean up.
- A round cannot be deleted while comments belong to it, so a sent comment never turns back into a draft. The check is deferred to the commit, so deleting a whole review still removes both.

## URL scheme

The CLI hands off to the app through the `diffraction://` scheme.
The single `rev` parameter lets the CLI pass its argument straight through.

| URL | Opens |
|---|---|
| `diffraction://diff?repo=<path>` | Working tree against HEAD. |
| `diffraction://diff?repo=<path>&staged=1` | Staged changes. |
| `diffraction://diff?repo=<path>&rev=<rev>` | A commit or range, using git's own revision syntax. |
| `diffraction://diff?repo=<path>&pr=<number>` | A pull request. |
| `diffraction://review/<id>` | A review, in its comparison. |
| `diffraction://thread/<id>` | A comment thread, scrolled into view. |

- `file`, `line`, and `side` parameters on a diff URL scroll to a location.
- URLs only open and navigate. No URL sends a review or changes data, because any web page can invoke a URL scheme.
- Opening a repo is not free of side effects, because git loads the repo's own config.
- A URL that names a repo the app has not opened before asks the user to confirm first.
- The app records each repo the user has opened, by its path with symlinks resolved.
- No git command runs in a repo until it is trusted.
- `diffraction .` from the user's own terminal does not ask, because the CLI proves the request came from the user (see [CLI handoff](#cli-handoff)).
- A folder chosen in the app's open panel is trusted, because the user chose it.
- `core.fsmonitor` is never used for listing changes or loading documents. Those commands pass `-c core.fsmonitor=false`.
- The built-in daemon creates and deletes a cookie file under `.git` on every query, which would break the rule that a load writes nothing. `diff-index` is fast enough without it.
- A command path in `core.fsmonitor` is overridden the same way, so the repository's config never names a command for git to run.
- The pinned diff flags already disable `diff.external` and textconv commands.

## CLI arguments

The CLI takes `[path] [revision]`, `--rev <revision>`, and `--staged`.

- With no revision, the CLI opens the working tree against HEAD.
- A revision uses git's own syntax: a commit, `a..b`, or `a...b`, as in [diff model](diff-model.md#types).
- The revision is passed to the app unchanged, in the URL's `rev` parameter, and the app resolves it.
- Before the handoff, the CLI checks that each side of the revision names a commit, with one `rev-parse` per side. A revision that does not, or a path that does not exist, is an error in the terminal with exit status 1, naming what was not found.
- The CLI resolves nothing else: the repository's top level, for the handoff, and these checks.
- One bare word that names an existing file or folder is a path. Any other bare word is a revision, opened in the current directory.
- `--rev` gives a revision with the same name as a file or folder. `--` gives a path that does not exist or looks like a revision.
- `--staged` cannot be combined with a revision, and `--rev` can be given only once.
- A revision that begins with `-`, is empty, or has control characters is rejected, as the URL parser rejects it.
- The reserved subcommands stay reserved as a first word. As a second word, they are revisions.
- Parsing lives in the review store module (`LaunchArguments`), so it is unit-tested.

## CLI install

- The CLI ships inside the app bundle at `Diffraction.app/Contents/Helpers/diffraction`.
- It cannot sit in `Contents/MacOS`, because the disk is case-insensitive and the app's executable is `Diffraction`.
- The app menu has "Install Command Line Tool…", which links `~/.local/bin/diffraction` to the bundled CLI.
- `~/.local/bin` needs no administrator rights, and Claude Code's own installer puts `claude` there.
- The link follows the app, so updating the app updates the CLI.
- The installer never replaces a file that is not a link.
- If `~/.local/bin` is not on the login shell's `PATH`, the app shows the line to add to a shell profile.
- Development builds use the same link, made by hand (see the README).
- The CLI opens the app bundle that contains it, so a development CLI never opens an installed copy.

## CLI handoff

The CLI proves to the app that the user ran it, so a repo opened from the terminal needs no confirmation.

1. The CLI resolves the repo's top level with git, running in the user's own shell.
2. It writes a token file into `~/Library/Application Support/Diffraction/Handoff/`, a folder only the user can write.
3. The file is named by 32 random bytes and holds the repo path and the time.
4. The CLI passes the token in the URL's `handoff` parameter.
5. The app accepts the token only if the file exists, is the user's own regular file, names the same repo, and is under two minutes old.
6. The app deletes the file whether or not it accepts it, so each token works once.

- A web page can invoke the URL scheme but cannot create files in Application Support.
- Any process running as the user could forge a token, but such a process can already run git itself.
- A forged or reused token falls back to the confirmation prompt.
- A token covers a repository, not a comparison. That is acceptable, because tokens are single-use, expire after two minutes, and only the user's own CLI issues them.
- Run inside a Claude Code session, the CLI also writes that session's id, socket, and configuration folder into the token file. The app takes a session only from a redeemed token, so a link cannot choose where a review is pushed (see [agentic features](agentic-features.md#choosing-the-session)).
- Checking the URL event's sender process was set aside. It relies on how Launch Services relays events, and ad hoc signed development builds have no stable signature to check.

## Main-thread watchdog

A timer on the main thread cannot report a hang of the main thread, so `MainThreadWatchdog` runs a thread of its own (issue #62).

- Every quarter of a second it sends the main queue a block that notes when it runs.
- When none has run for 2 seconds, it logs a fault under the `watchdog` category, naming what `ActivityLog` says is under way: comparing changes since a round, re-anchoring, wrapping lines, or laying out rows, each with how long it has run. When the main thread answers again, it logs how long the stall was.
- During a stall it leaves `main-thread-hang.json` in the store's folder, and removes it when the main thread answers. A launch that finds the file says the previous session hung, what it was doing, and how to read the log.
- A modal alert holds up the main queue while it waits for a click, so alerts mark themselves as waiting for the user, and the watchdog says nothing while only they are under way. The previous hang's alert runs from the run loop, not a task, so the main queue keeps running behind it.
- It uses the suspending clock, so a Mac waking from sleep is not a stall.

The `stall:3` driver step blocks the main thread to see it, and `-DiffractionChangesSinceTimeLimit 0.05` shortens Changes Since's time limit to see its banner.

## Open questions

- **Trackpad scrolling**: the spike scrolled programmatically; verify real trackpad scrolling early.
- **Horizontal flings on very long lines**: lines over 4,096 points draw a window around the viewport, and a fast fling redraws every long row's window about every other frame, so the long-lines sample misses the budget on 167 of 600 frames. Drawing ahead off the main thread, or narrower tiles drawn as they enter, are the candidates. Lines under 4,096 points never redraw. With **Wrap Lines** on, nothing flings sideways (see [Wrapped lines](#wrapped-lines)).
- **Fast scrolling through very tall wrapped rows**: a row's tiles are drawn on the main thread, so fast scrolling through the long-lines sample wrapped misses the budget in bursts of about 20 ms. How long a burst takes depends on the text size, because a smaller font puts more text in each tile: before issue #55, p99 was 51–61 ms at 9 points and 22–40 at 12. It is now 21–23 ms at 9 points and 21–22 at 12 (see [Wrapped lines](#wrapped-lines)). Those are from a 1x display, and tiles take longer to draw on a Retina one. Smaller tiles, or drawing them off the main thread, are the candidates.
- **Very long lines and vertical scrolling**: a file whose lines do not fit the typesetting cache retypesets each row that enters, so fast scrolling misses the budget on about 400 frames. Decide how much memory to spend on it.
- **Refresh cases not yet covered**: a comparison whose base moves is mapped but not tested against real history.
- **Files that leave the diff**: decide what is shown for a file that has comments but is reverted to its base.
- **Reply-arrival glitch**: a SwiftUI thread draws up to 6 ms late when a reply arrives; try removing text selection from messages first.
- **Thread recycling**: threads stay in the view hierarchy off screen; decide what happens with hundreds of threads.
- **Thread input**: test real key events, IME, undo, and VoiceOver in SwiftUI threads.
- **MCP soak**: the spike made 40,000 calls in two minutes; test a server left idle for days, and the app and a server writing at once.
- **Query quality**: some languages ship few highlight patterns; expect more local queries for the main languages, like TypeScript's.
- **Header files**: `.h` is ambiguous between C, C++, and Objective-C, and `.gitattributes` language overrides are not built.
- **Intel Macs**: building for Apple silicon only halves the installed size of the grammars.
- **Filter drivers**: `.gitattributes` filters, such as Git LFS, run a configured command when git hashes a working-tree file; decide whether trust confirmation is enough protection.
- **Bundle identifier**: `dev.diffraction.Diffraction` is a placeholder; choose the real one before Developer ID signing.
- **macOS 26 testing**: development and the spike ran on macOS 27; set up a macOS 26 machine or VM.
- **Updates**: an update mechanism is needed before distributing to other people.

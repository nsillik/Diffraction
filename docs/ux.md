# User Experience

Diffraction follows the macOS 26 design language and the Human Interface Guidelines.
Kaleidoscope is the starting point, not the template.

## Principles

- **The diff is the content, and it stays plain.** The diff view, inline comment threads, and image canvases use no Liquid Glass.
- **Chrome floats in glass.** The toolbar, sidebar, and inspector are standard system components and take the system appearance.
- **Chrome is monochrome.** The diff is already colourful, so only the primary action is tinted.
- **Comments are inline, never modal.** The composer opens in place below the line.
- **Colour never carries meaning alone.** Added and removed lines also get `+` and `−` gutter marks.
- **Nothing depends on hover.** Every hover affordance has a click and a keyboard path.
- **Every command is in the menu bar.** The toolbar is customisable, so it is never the only route to a command.

## Window layout

A window has three panes.

| Pane | Contents |
|---|---|
| Sidebar | Commit stepping, then the changed files. |
| Centre | The diff. |
| Inspector | The review's threads and their status. It can be hidden. |

- Text diffs scroll horizontally under the sidebar.
- Image diffs use the background extension effect under the sidebar and inspector.
- A scroll edge effect separates the toolbar from the diff, not an opaque bar.
- Nothing critical sits at the bottom edge of the window.

## Sidebar

- For a range of commits, a Commits section at the top lists "All Changes", then each commit of the range, oldest first, with its subject, short id, and author.
- Choosing a commit shows its diff against its first parent in place of the range's, with a banner that names it and has Show All Changes. **Navigate › Next Commit** (⌃⌘]), **Previous Commit** (⌃⌘[), and **All Changes** (⌃⌘0) step through them.
- A commit's diff has no comments, since comments belong to the range's review, and a commit's lines are usually not the code now. `c`, a click on a line number, and the gutter on hover say so, and point to All Changes (see [Comments in other diffs](#comments-in-other-diffs)). Search, the layout, and hiding whitespace work in it as in the range.
- A single commit, the working tree, and staged changes have no Commits section.
- Files are grouped by directory with compacted paths by default.
- **Settings › General › Show folders as a full tree** switches to a full-depth directory tree. Folders start expanded, including ones that appear later, such as a folder an agent creates; only folders the reader collapses stay collapsed.
- Each file shows its status, its lines added and removed, such as `+12 −3`, and a "viewed" button.
- Counts are monochrome, as chrome is; the signs carry the meaning. A zero count is left out, as in the headers. They count what the diff shows, so hiding whitespace changes changes them, as it changes the file headers' counts.
- A file shown without its text has no counts. Its row says why instead: Binary, Too large, Folder for a collapsed untracked folder, Submodule, Conflict, or Not local.
- The footer totals the comparison: its files, untracked files, and lines added and removed by files shown as text, such as "12 changed files, 1 untracked, +340 −120".

### Filtering

- The search field at the top of the sidebar filters files by path, ignoring case.
- The type menu above the files lists each type present, its extension or, for a file without one such as `Makefile`, its name, with how many files have it. Choosing types shows only those.
- Both filters apply together. The footer then says "Showing 3 of 12", with Clear Filter.
- The filter applies to the sidebar only. The diff still shows every file, so nothing with comments or changes leaves the scroll, and Next File still visits every file.

### Viewed marks

- A file's viewed button, or **Review › Mark as Viewed** (⌥⌘V) for the current file, marks it viewed. A viewed row shows a filled check and is dimmed.
- The footer says how many files are viewed.
- Marks belong to the comparison, in this worktree, and are kept in the review database whether or not a review has started.
- The changes since a round show no marks.

## Diff area

- All files appear in one continuous scroll with sticky file headers.
- A one-file-at-a-time mode may come later as a user preference.
- Diff colours have light, dark, and increased-contrast variants.
- Selection and sidebar icons follow the user's accent colour.
- A file the highlighter gave up on, after a second of work, is drawn uncoloured, and its header says so: "new side uncoloured, too slow". In a narrow window the note keeps its start, where a path keeps both ends, and the header's tooltip has the whole text.
- Within a removed line and the added line beside it, the words that changed have a stronger tint and an underline in the colour of the gutter's `+` or `−`. A pair with little in common gets none, because the whole line changed.
- **View › Wrap Lines** (⌥⌘L), and its setting in Settings › General, wrap long lines to the width of their side (issue #44). It is off by default, saved, and applies to every window. A wrapped line keeps one line number and one `+` or `−`, on its first visual line, and its continuation lines line up after its indent. Side by side, a row is as tall as its taller side. Lines break after a space, or in the middle of a word too long for a line. Word highlights, search matches, the selection, comments, and the cursor follow the wrapped text, and stepping to a match scrolls to its visual line. Resizing the window or the inspector wraps the lines again, and the row being read stays where it is. Off, long lines scroll sideways.
- **View › Hide Whitespace Changes**, and its toolbar toggle, leave out whitespace changes, as `git diff -w` does. Lines that differ only in whitespace then show as unchanged, and a file whose only changes are whitespace stays listed with no changed lines. The window reloads and keeps the reader's file and line.

## Text size

The user found the diff hard to read at its fixed size, so its font and size can be chosen (issue #17).

- **Settings › General › Diff** chooses the font and the size. The font list holds the installed fixed-pitch families, after the system's monospaced font, SF Mono, which is the default. The default size is 12 points.
- **View › Bigger** (⌘+, or ⌘=), **Smaller** (⌘−), and **Actual Size** (⌘0) step the size through 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28, and 32 points, and save it as the setting. At either end, and at 12 points for Actual Size, they beep.
- A change applies at once to every open window. The line being read stays where it was on screen: the cursor's line if it is on screen, and otherwise the line just below the sticky header. It stays there while comment threads take their new size, and an open composer stays below its line.
- The space between lines grows with the size, so large text is as easy to read as the default.
- Everything in the diff scales with the size: the text, line numbers, row heights, the gutter and its `+` and `−` marks, file headers and the sticky header, collapsed rows and their buttons, notices, and word and search highlights.
- Comment threads, the composer, and the inspector's note field follow the diff's size, inline and when a thread is opened in the inspector. The padding of threads and the composer scales with it. Their buttons become regular-sized from 18 points.
- The sidebar, the toolbar, the find bar, the banners, and the inspector's list follow the system's text size.
- Only fixed-pitch fonts are offered, because the diff places ASCII text by the width of one character. A chosen font that is later uninstalled falls back to SF Mono, and Settings says it is not installed.

## Layouts

The diff is side by side, or unified in one column.

- The toolbar's layout switch and **View › Unified Layout** (⌥⌘U) change it. New windows open in the layout chosen last.
- Unified, each change shows its removed lines above its added lines. The gutter has an old and a new line-number column, then the `+` or `−`.
- Word-level highlights, comments, expanding context, hiding whitespace, and live refresh work the same in both.
- Switching keeps the cursor's line where it was on screen, and keeps the selection, the comments, and the lines shown.

In the unified layout:

- `j` and `k` stop on every line. The cursor is on the side the line shows: a changed line's own side, and the new side for an unchanged line. So a comment or a line range started on an unchanged line is on the new side.
- `h` and `l` go to the nearest line of the other side, so from a removed line they reach the added lines. On an unchanged line they do nothing.
- With whitespace changes hidden, an unchanged line whose sides differ only in whitespace shows its new side's text, where side by side shows each side's.
- Next Change goes to a change's first line, removed or added.
- A line range, or a mouse selection, stays on the side it started on. It covers that side's lines and the unchanged lines between them; lines of the other side inside it are neither highlighted nor copied.
- A click on a line number starts a comment on that line. On an unchanged line, the old number column comments on the old side and the new one on the new side.
- Comment threads span the column.

## Search

One search covers the whole diff, every file at once.

- The search field leads the toolbar's trailing items, beside Reload, before the agent session, Send to Agent, and the inspector toggle. With the inspector open, it stays over the diff, and the review's controls sit over the inspector (issue #34). **Edit › Search Diff…** (⌘F), or `/` in the diff, puts the keys in it.
- In a window narrower than 1,250 points, the toolbar shows a magnifying glass instead, and the field opens in the find bar under the toolbar, and the session button shows its icon alone, so the toolbar keeps its width and Send to Agent and the inspector toggle stay out of the overflow menu. The bar closes again if the field is left empty.
- Typing searches, ignoring case, after a short pause. Every match is outlined in the scroll, and the first match at or after the cursor, or the top of the screen, becomes current: filled as well as outlined, with the cursor on its line, scrolled into view.
- Return goes to the next match and gives the keys back to the diff. There, `n` and `N` step forward and back, as do **Edit › Find Next** (⌘G) and **Find Previous** (⇧⌘G) anywhere. Stepping wraps around.
- While a search is on, a slim find bar sits under the toolbar, above the diff and above any banner. It says where you are, such as "3 of 120 in 8 files, 5 hidden", and has previous and next buttons and Done. It shows with the sidebar hidden too. The toolbar keeps its controls, so Send to Agent stays out of the overflow menu.
- The sidebar shows each file's match count in a filled badge. A file whose matches are all in collapsed lines gets an outlined badge with their count.
- Done, clearing the field, or Escape in it, ends the search.
- The search covers every line the diff shows: removed and added lines, and unchanged lines once. An unchanged line's match is marked on both sides.
- Lines hidden in collapsed rows are not matches, but each collapsed row says how many it hides, such as "141 unchanged lines · 3 matches", and the status counts them: "3 of 120 in 8 files, 3 hidden", or "No matches in shown lines, 3 hidden". "No matches" waits until the hidden lines are counted, so it is never said for text that is only hidden.
- A collapsed row that hides matches is a stop for `n` and `N`, in row order with the matches, so hidden matches are never out of reach. On it, the status says "2 hidden here", and Return shows the lines and makes the first match among them current.
- VoiceOver announces the status when the current match changes, and on a collapsed row, "2 matches in collapsed lines. Press Return to show them."
- A search stops at 50,000 matches, and the count then says "50,000+".
- The search follows the diff: after a live refresh, a reveal, or a layout switch, its matches move with their lines at once, and the files that changed are searched again. A match in a file whose text changed waits for the new search. The current match stays current if it is still there.
- It searches whichever diff is shown, the review's or the changes since a round.

## Go to Window

**Window › Go to Window…** (⌘K) opens a small floating panel that searches the open windows, for when there is one per worktree (issue #75).

- It opens at the top centre of the current window, or of the screen without one, with the keys in its search field. ⌘K again, Escape, or losing the keys closes it.
- Each row shows the worktree folder's name, its repository if that has another name, the branch, the comparison, the review's state, and its agent session's name.
- The state is "Approved", "Waiting for the agent", or the number of open threads.
- With nothing typed, the windows are listed most recently used first, with the one before the current window selected. So ⌘K then Return goes back to the previous window.
- Typing matches characters in order, not always together, and favours path components and word starts, so "sw9373" finds `nsillik-sw-9373-list-detail-type`. Matched characters are bold and underlined.
- Each word typed must match some part of the row, so "atlas login" finds a branch in one repository.
- The up and down arrows, or ⌃P and ⌃N, move the selection. Return or a click brings the window forward, from the Dock, full screen, or another Space too.
- VoiceOver announces the selected row as it changes, because the keys stay in the search field.
- The branch is read again when the panel opens, since an agent may have switched it.

## Generated files

- Lockfiles, such as `package-lock.json`, `yarn.lock`, `Package.resolved`, `Cargo.lock`, and `go.sum`, and files `.gitattributes` marks `linguist-generated`, are collapsed: the file's header, then one row with its counts and a Show Diff button.
- `-linguist-generated` in `.gitattributes` shows a lockfile in full.
- They stay in the sidebar with their counts and a Generated label, count in the totals, and can be marked viewed. Showing the diff keeps the viewed mark.
- A generated file with a line comment is always shown in full, so a comment never loses its lines to a collapse. The same holds for what an agent reads through `show_review`.
- For a comparison that ends at a commit, the commit's own `.gitattributes` decides.
- A click on the row, its button, or Return shows the diff, and it stays shown in that window across live refresh. VoiceOver offers Show Diff as an action.

## Image diff

Milestone 5 shows image files, mainly snapshot-test images, in four modes (see [base features](base-features.md#image-diff)).

- An image file's row in the diff says its format and has **Show Image**. Clicking the row, or the file in the sidebar, opens the image diff in place of the diff.
- PNG, JPEG, HEIC, GIF (its first frame), and TIFF are shown, by the file's extension, including images stored in Git LFS (issue #71). Their row says "PNG image in Git LFS."
- A version in Git LFS that is not downloaded says so in its pane, with its size, a short oid, and the command to download it. The other side still shows.
- Another file in Git LFS says "Stored in Git LFS: 310 KB (2960891) → 320 KB (4105b63)." with **Show Pointer Diff**, which shows its pointers as text.
- A banner names the file on its first row, beside the controls. Its second row, across the banner's whole width so a narrow window does not cut it short, says whether the file was added, deleted, or modified, both sizes in pixels, the `@2x` or `@3x` scale from the name, and how many frames a GIF has.
- Then the second row says what changed, such as "6 pixels changed, in 3 × 2 px at 150, 100", "3.2% of pixels changed", or "No pixels changed". It shows "Comparing…" while the images are compared. It wraps onto a second line rather than being cut.
  - A short note follows when the comparison was not exact: "JPEG noise ignored" or "HEIC noise ignored", naming the format, "colour rounding ignored", or "16-bit levels rounded". The line's help says each in full.
  - A pair too large to compare at full size is compared at reduced size, with "compared at reduced size" after what it found. Finding nothing there reads "No change found at reduced size", not "No pixels changed", since a small change can be averaged away.
  - An added or deleted image has no such line.
- The image diff opens in the mode last picked in the window, so stepping through snapshots keeps Difference or Split. An added or deleted image opens in Two-Up.
- **Two-Up** shows the old image on the left and the new on the right. Zooming or scrolling one moves the other the same way.
- **One-Up** shows one at a time in place, and its button, or **Space** in the image, switches between them.
- **Difference** shows both images greyed and dimmed, with every changed pixel red. A red box surrounds the change, so a change of a few pixels is easy to find in a large image zoomed out.
- **Split** shows the old image left of a divider and the new image right of it. A click or drag in the image moves the divider there, and the left and right arrows move it by a hundredth of the width, or a tenth with Shift.
- Difference and Split need both images. For an added or deleted image they say there is nothing to compare.
- Images sit at the top left of their side at their size in points, so images of different sizes line up from that corner. An `@2x` image draws at half its pixels, one pixel to a pixel on a Retina display.
- A large image fits the view when it opens, and a small one shows at its size. **Fit** (⌘9) and **Actual Size** (⌥⌘0) change it, and a pinch zooms. Zoomed in, pixels are sharp squares.
- A checkerboard shows through an image with transparency. The canvas around the images is the neutral grey of Preview.
- An added or deleted image says which side it lacks.
- What counts as a change:
  - Every pixel is compared, with the images aligned top left. A pixel only one image covers has changed.
  - PNG, GIF, and TIFF pairs in one colour space compare exactly, so a one-level change in one pixel shows.
  - JPEG and HEIC ignore differences of up to 3 levels a channel, which re-encoding causes. So do images in two colour spaces, for the rounding of converting them.
- Images take comments on the whole file only. **Comment** goes back to the diff and opens one below the file's header.
- **Show All Changes**, or Escape, goes back to the diff, at the image's file. Choosing another file in the sidebar does too.
- The image diff works in the review's diff, the changes since a round, and a commit of a range.
- The canvas uses no Liquid Glass, and extends under the sidebar and the inspector.

## Expanding context

Unchanged lines between changes are collapsed into one row, such as "47 unchanged lines (12–58)". Fewer than four unchanged lines are never collapsed.

- A collapsed row always shows three buttons: Show All, Show First 20, and Show Last 20. A region too short for a step of 20 to leave four lines hidden shows only Show All.
- Show First 20 shows the lines just below the change above, and Show Last 20 the lines just above the change below.
- A click anywhere else on the row shows every hidden line.
- Return on a collapsed row shows every hidden line. **View › Show All Hidden Lines**, **Show First 20 Hidden Lines**, and **Show Last 20 Hidden Lines** act on the collapsed row under the cursor, and VoiceOver offers them as actions.
- After a step, the cursor stays on what is left of the region, so Return or the menu can show more. When nothing is left, it moves to the first line shown.
- The top of the viewport stays where it was, so the lines push what is below them down.
- Shown lines stay shown across live refresh, reloads, and the whitespace toggle.

## Live updates

The diff updates automatically when the code changes, with no refresh banner.

- The view stays anchored on the line being read, so changes above it do not move the reader's place.
- An open comment composer survives, and its comment re-anchors (see [agentic features](agentic-features.md)).
- A comment whose lines were partly edited stays inline at the surviving lines, marked "changed".
- When the line being read is deleted, the next surviving row takes its place on screen and the cursor moves to it.
- A comment whose lines disappear is marked outdated and stays visible in the inspector.
- A file's "viewed" checkmark resets when the file changes after it was ticked.
- Each checkmark stores the file's version in the database: both sides' blob ids and modes, so the app can detect the change (see [tech stack](tech-stack.md#how-milestone-2-builds-it-1)).
- The sidebar marks files that have just updated with a dot in the accent colour, for eight seconds after each update.
- If live updates stop, such as when the repository moves, the sidebar's footer says so and offers Try Again. They also resume on their own once the repository is back.
- If several refreshes in a row fail, such as during a rebase, the footer says so until one succeeds.
- While an edited file's new text loads, its unchanged lines keep showing, so the file never flashes empty.
- Refreshes wait while a mouse selection is being dragged.

## Toolbar

| Position | Items |
|---|---|
| Leading | Sidebar toggle, and a title naming the comparison. |
| Centre | Changes since the last round, layout switch, whitespace toggle, previous and next change. |
| Trailing | Three groups (issue #48): Reload and search, in one capsule; the agent session, and "Send to agent" with its ▾ in a capsule of their own; the inspector toggle, alone at the trailing end. |

- "Send to agent" is the single prominent, tinted action. It pushes the prompt to the review's Claude Code session, or copies it (see [agentic features](agentic-features.md#live-push)), and its shortcut is ⌥⌘S.
- With no draft and no open thread, it becomes **Approve**, with a checkmark, in the same place (see [agentic features](agentic-features.md#approving)). **Review › Approve Without Notifying** only records the approval, and **Review › Approve With Note** approves with a draft review comment as its note.
- Send or Approve and the ▾ beside it share one capsule. It is tinted whenever the button can be pressed, such as when there are comments to send, and plain otherwise, such as while a send is in flight, so a disabled button never looks pressable (issues #35 and #57). In an inactive window it is plain, as other tinted controls are.
- A ▾ beside it lists Send Again, Approve With Note, Approve Without Notifying, and **Mark as Reviewed** (⌥⌘K), which makes changes since start here and tells the agent nothing (see [agentic features](agentic-features.md#mark-as-reviewed), issue #63). The two keep one width together in every state.
- Sending or approving with comments typed but not saved asks first, in a sheet with Send Anyway (or Approve Anyway) and Cancel, the default (see [agentic features](agentic-features.md#copy-as-prompt-as-milestone-2-builds-it), issue #61).
- After a send, Send to Agent stays disabled until there is something new: a draft, or a reply, reopen, or edit in a sent thread. Its help and the inspector's summary say the review was sent and is waiting for the agent, or, where the agent replied and left a thread open, that it answered and the user can reply or resolve. **Review › Send Again** repeats the latest round's prompt without a new round (issue #46).
- The agent session button names the session Send pushes to, "Any Session Here", or "Copy Prompt". It opens a sheet to change it, as does **Review › Choose Agent Session…**.
- Every trailing item keeps one width. The session button is as wide as "Any Session Here" and shortens a longer name in the middle, such as "nsillik-…-docs-4a". The whole name is in its help and at the top of the inspector. Send to Agent and Approve share one width, tinted or plain (issues #47 and #48).
- The changes-since banner has the file headers' margins, so its title starts where their badges do, and Show Whole Review ends where their comment buttons do.
- The centre group collapses into the system overflow menu when the window narrows.

## Adding a comment

There are three ways to start a comment on a line.

- A `+` that appears in the gutter on hover.
- Clicking a line number.
- A keyboard shortcut on the current line.

How milestone 2 builds them:

- The `+` covers the change mark of the line under the pointer, on the side under it, while the window is key.
- A click on a line number, or the change mark beside it, starts a comment on that line and moves the cursor there. A click on the text still places the cursor and selects.
- `c` comments on the cursor's line, or on the lines of a `v` range or a selection. A range stays on one side and in one file.
- **Review › Comment on Line** (⌥⌘C) does what `c` does. **Comment on File** (⇧⌥⌘C) comments on the file the cursor is in. **Comment on Review** (⌃⌥⌘C), or `C` in the diff, puts the keys in the inspector's note field, and opens the inspector if it is closed (see [Inspector](#inspector), issue #76).
- Each file header, including the sticky one, has a comment button for the whole file.
- In a composer, Return adds a line, ⌘↩ saves, and Escape closes it and keeps the text for next time. Cancel discards the text. Saving returns the keys to the diff.
- The comment field has no Writing Tools. The system floats a Writing Tools button beside a text field, and it stayed behind when a thread moved as rows above it grew.

### Comments in other diffs

The user decided that the changes since a round take comments on their new side (issue #38).

- **Changes since my review.** The new side is the code now, the same version as the review's new side. A comment there anchors to the review's diff, on the same file and line, and shows in both views. Threads on the new side, file threads, and review threads show in both too; threads on the old side show only in the review, whose old side is the base.
- The old side there is the round's snapshot. The old side of an unchanged line is the same text as its new side, so `c` or a click there comments on the new side. A line removed since the round cannot take a comment. On hover the gutter shows a dimmed button whose tooltip says why, and `c`, a click on the line number, or that button says so in a popover at the line: "Removed since round 2, so it cannot be commented on. Comment on the lines that replaced it." VoiceOver hears it too.
- A file the review's diff no longer shows, such as one the agent reverted to the base since the round, is still in the changes since, but the review has nowhere to put a comment on it. Its lines and the file itself refuse a comment the same way, with "B.swift now matches the review's base, so it is not in the review and cannot be commented on. Comment on the review instead.", and its header has no comment button.
- File and review comments work there as in the review. A review comment belongs to the review, not the view, so the note field works the same.
- **A commit's diff,** from per-commit stepping, takes no comments. A commit's new side is usually not the code now, so a comment there could not keep its place. The same hover, `c`, and click say: "Comments belong to the whole range, not one commit. Choose All Changes (⌃⌘0) to comment."

The draft review's comment count shows in the toolbar or inspector. In milestone 2 it shows in the sidebar's footer, with any reason comments are unavailable, and at the top of the inspector.

## Inspector

- The inspector lists the review's threads in sections by status: Open, Addressed, and Resolved, with the latest activity first in each (issue #73). Activity is writing the comment, a reply, an edit, or a status change. Replies inside a thread stay oldest first.
- The thread last clicked stays marked, and stays where it is on screen when the order changes, unless the reader scrolled away from it. A thread open in the inspector keeps its section and its place until it is closed.
- Its top says how many threads there are, how many are open, drafts, and outdated, whether the latest round approved the changes, and has a Comment on Review button, which puts the keys in the note field.
- Each row shows the thread's id, where it points now, its Draft and anchor badges, the first line of its text, and its reply count.
- Clicking a row scrolls the diff to the thread and expands it.
- An outdated thread has no place in the diff, so clicking it opens it in the inspector instead, with the lines it was written on.
- A file comment is outdated while its file is not in the diff, such as after an untracked file is deleted or a change is reverted (issue #77). It returns below the file's header when the file comes back, and follows a rename that the diff shows.
- In a narrow thread, such as one open in the inspector, the header's badges go below its title, so each stays whole.
- A thread that re-anchoring ran out of time for shows Not Placed Yet, and opens in the inspector the same way, until the next refresh places it (issue #62).
- With no threads, the inspector says how to start a comment.
- The bottom of the inspector always has a field, "Note to agent…", which adds review comments (issue #76).
  - It starts one line tall, grows with its text up to six lines, and then scrolls.
  - ⌘↩ saves the text as a draft review comment and clears the field, which keeps the keys for the next note. Return adds a line. Escape gives the keys back to the diff and keeps the text.
  - The draft shows in the Open section and above the first file. The rows on screen stay where they are, unless the whole diff fits in the window.
  - Text in the field is an unsaved comment. It survives the inspector closing, and sending, approving, or closing the window warns about it.
  - While the review takes no comments, such as while a commit shows, the field is disabled and says why.
- Below the threads, the inspector lists the review's rounds, newest first: when each was sent, its new comments, how it reached the agent, who picked it up, and what its snapshot could not keep. An approval is labelled Approved.

## Keyboard

- The diff has a highlighted current line, which acts as a cursor in the read-only view.
- Standard mode uses arrow keys and conventional macOS shortcuts.
- Next change, next file, comment on line, mark viewed, and send review all have shortcuts and menu items.

### Vim-style keys

| Key | Action |
|---|---|
| `j` / `k` | Move the current line down or up. |
| `v` | Start a line range from the current line, for multi-line comments. |
| `c` | Comment on the current line or range. |
| `C` | Comment on the review, in the inspector's note field. |
| `/` | Start a search: put the keys in the search field. |
| `n` / `N` | Jump to the next or previous search match. |

Shift-arrow extends a range in standard mode.

### Cursor

- The cursor sits on one side of one row, because a comment anchors to one side.
- It stops on lines, collapsed rows, and notices, and skips file headers and filler.
- On the new side, `j` and `k` move past a wholly deleted file, whose new side is all filler, to the next file; this is intended.
- Collapsed rows and notices span both sides, and the cursor keeps its side across them.
- `j` and `k`, or the up and down arrows, move it one stop.
- `h` and `l`, or the left and right arrows, switch sides on the same row.
- On a row where the other side is filler, switching goes to the nearest line of the same file on that side, preferring the one below.
- Switching does nothing in a file without that side, such as the old side of an added file.
- When the cursor is scrolled out of view, the next move starts from the first or last stop on screen.
- A line range stays on one side, and switching sides ends it.
- A mouse selection also stays on the side where it started.
- Copying skips filler, headers, collapsed rows, and notices. A line range copies whole lines.
- Space and Shift-Space scroll by a page.

| Command | Shortcut |
|---|---|
| Show Changes Since Last Round, or the point chosen in the window, and Show Whole Review | ⌥⌘R |
| Next Change | ⌥⌘↓ |
| Previous Change | ⌥⌘↑ |
| Next File | ⌃⌘↓ |
| Previous File | ⌃⌘↑ |
| Comment on Line | ⌥⌘C |
| Comment on File | ⇧⌥⌘C |
| Comment on Review | ⌃⌥⌘C |

- A change is a run of changed rows, or a notice, which stands for a whole file.
- Previous Change and Previous File go to the start of the current change or file first.
- The sidebar shows the current file: the cursor's file while the cursor is on screen, and otherwise the file under a reading line a third of the way down the viewport, so a file whose last lines are at the top no longer counts as the one being read (issue #20). Scrolled to the bottom, it is the last file, however short. The sticky header still labels the rows under it.
- A file chosen in the sidebar stays selected until the reader scrolls, even when it is too near the end to reach the top.
- **Comment on File** uses the current file when there is no cursor.

## Open questions

- **Narrow windows**: decide when the sidebar auto-collapses and whether side-by-side falls back to unified.
- **Content insets**: text should scroll under the sidebar; decide insets so the line-number gutter is not hidden under glass. In milestone 1 the diff sits beside the sidebar, and the sticky header sits just below the toolbar, at the scroll view's automatic top inset.
- **Touch**: the HIG added touch guidance for Macs with touch displays in October 2026; check target sizes once the views exist.

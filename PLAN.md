# Diffraction Plan

Diffraction is a native macOS git diff viewer built for reviewing agent-written code.
You review a diff, leave inline comments, and send them to an agent as a review.
The agent replies and makes changes, and the diff refreshes.

## Scope

- Git only. Any git diff can be opened, including a PR's diff.
- Read-only. Diffraction never changes your working tree, index, or branches.
- Built for one person first, with distribution to others as a later goal.

## Documents

| Doc | Contents |
|---|---|
| [Tech stack](docs/tech-stack.md) | Languages, frameworks, package layout, distribution. |
| [Base features](docs/base-features.md) | The diff viewer: must-haves and nice-to-haves. |
| [Diff model](docs/diff-model.md) | The diff document, file content, and highlight types shared by the Git module, the highlighter, and the diff view. |
| [User experience](docs/ux.md) | Window layout, design principles, and keyboard model. |
| [Agentic features](docs/agentic-features.md) | Comments, reviews, and delivery to agents. |
| [Future features](docs/future-features.md) | Ideas deferred past v1, and things ruled out. |

## Milestones

The plan reaches a usable review loop on a lean viewer, then widens.

| # | Milestone | Contents | You can |
|---|---|---|---|
| 0 | Skeleton | Tuist project and modules, tool lookup for `git`, `gh`, and `claude`, CLI install, a minimal URL handler, bare launch. | Run `diffraction .` and get a window. |
| 1 | Read a diff | Working tree (with untracked files), commit, and range comparisons. Side-by-side view, syntax highlighting, sidebar with directory grouping, keyboard cursor and navigation, live refresh. | Read agent changes as they happen. |
| 2 | Review by hand | Comments at line, file, and review level. Inline threads and the inspector. Review store, MCP server, CLI, setup command, copy-as-prompt. | Review, then paste a prompt to the agent. |
| 3 | Agent loop | Live push to the session that launched the review, rounds, snapshots, "changes since my review", re-anchoring. | Run the full loop with one click. |
| 4 | Complete the viewer | Unified layout, word-level highlights, whitespace toggle, expandable context (#21), viewed marks, one changeset-wide search, per-commit stepping, staged comparison, full-depth tree preference, collapsed generated files. File filter by name and type (#16), diffstat (#19), sidebar current file (#20), untracked folder over a deleted file (#24). | Use every text-diff must-have. |
| 5 | Image diff | All four image comparison modes. | Review snapshot images. |
| 6 | Entry points | PR opening, the full URL scheme, `git difftool`, multiple windows. | Open anything from anywhere. |

The viewer is deliberately incomplete until milestone 4.

Image diff comes before entry points, because snapshot-test images are in daily use now and entry points still have open questions.

### Status

| Milestone | State |
|---|---|
| 0 | Done on 2026-11-15. |
| 1 | Done on 2026-11-15. |
| 2 | Done on 2026-11-15. |
| 3 | Done on 2026-11-16. |
| 4 | Done on 2026-11-17. |
| Bug-fix round | Done on 2026-11-17. |
| Second bug-fix round | Done on 2026-11-18. |
| Third bug-fix round | Done on 2026-11-19. |
| 5 | Done on 2026-11-20. |
| 6 | Not started. |

Milestone 1 also delivered two things planned for later milestones.

- The staged comparison works, from the URL scheme and from `diffraction --staged`.
- The CLI opens a commit or range, as `diffraction [path] [revision]`.

Milestone 5 shows image files, mainly snapshot-test images, in place of the diff (see [user experience](docs/ux.md#image-diff)).

- PNG, JPEG, HEIC, GIF (its first frame), and TIFF open from their row's Show Image or the sidebar, in the review's diff, the changes since a round, and a commit of a range.
- **Two-Up** with synced zoom and pan, **One-Up** switched with Space, **Difference** with changed pixels red and a box around them, and **Split** with a divider dragged or moved with the arrow keys.
- A line says what changed: the share or count of pixels and the changed area's box. Lossless pairs compare exactly, so a one-level change shows; JPEG and HEIC ignore 3 levels of noise.
- Both sides are drawn into one working space chosen for the pair, which keeps every level: their shared space, sRGB for greys that stay exact there, or extended sRGB in half floats.
- ImageIO decodes off the main actor, at most 4,096 pixels on a side. Comparing runs off the main actor in bands, and Core Image draws Difference's image.
- Images take comments on the whole file. The canvas uses no Liquid Glass and extends under the sidebar and the inspector.

After milestone 5, images stored in Git LFS open in the image diff too (#71).
- The content is read from the working tree, a review's copy, or the local LFS store, checked by size and SHA-256, and never by running git-lfs, so nothing is written into the repository.
- A version that is not downloaded says how to get it.
- A round copies its LFS images' content, so the changes since it survive a pruned store.
- Other LFS files show their sizes and short oids, with Show Pointer Diff.

Milestone 5 left these gaps open.

- The screen was locked throughout, so pinch zoom, dragging one Two-Up pane to watch the other follow, and the canvas under the sidebar and inspector were not checked by hand. Split's drag ran through the development driver's mouse events.
- VoiceOver was not run on the canvas's labels, Split's arrow keys, or the row's Show Image action.
- A huge image's peak memory while decoding was not measured; ImageIO's thumbnail call is what bounds it.
- A pair whose sides take more than 512 MB decoded together, such as two 8-bit 8,200 × 8,200 images, is compared at reduced size. A small change can be missed there, so finding none reads "No change found at reduced size", and counts are approximate: a 400-pixel change in a 6,000-pixel-wide image counted as 511. Smaller pairs, though downsampled for display, are compared at full size.
- Two sides in different colour spaces ignore 3 levels of rounding, so a smaller real change between them does not count, and a few dark, saturated colours count as changed with no change.
- A commit step's LFS image reads a review's copies only after the window reloads, if the review was created after the window opened. Before that it reads the local store.
- The comparison grid is in pixels, so a pair whose names give different scales, such as a rename from `icon.png` to `icon@2x.png`, lines up in Difference by pixels and in Two-Up by points.

A third bug-fix round took the next issues from daily use.

- Turning on the changes since a round could hang the window (#62). The hang was not reproduced, so its cause is not proven. Every step it could have stalled in now has a limit:
  - Comparing gives up after 20 seconds, with **Try Again** and **Show Whole Review**.
  - Re-anchoring has a time budget, and comments it has not placed yet say so.
  - Laying out the diff draws at most 2,000 rows at a time, and a view that leaves its window lets go of its model.
  - A watchdog logs main-thread stalls over 2 seconds, with what was under way. If the app is quit during one, the next launch says so.
- Send to Agent and Approve warn when comments are still being written, with **Send Anyway** or **Approve Anyway** and **Cancel**, the default (#61).
- **Mark as Reviewed**, from the ▾ beside Send or Approve and **Review › Mark as Reviewed** (⌥⌘K), closes a round as a checkpoint without sending anything, so the changes since start there. The next send tells the agent. **Undo** takes it back while no comment has changed since (#63).
- Each review remembers whether its changes since a round were showing, and shows them again when reopened (#56).
- After a rebase onto a moved upstream branch, the changes since a round leave out upstream's changes, with a count and **Show** in the banner. The whole review's base moves too. Commits the agent made or rebased are never counted as upstream's, and once its work is on the upstream branch, the base stays. Nothing is written into the repository (#60).

The third bug-fix round left these gaps open.

- The screen was locked throughout, so the warning sheet, the ▾ menu, and the banners were checked in in-process renders and through the development driver, not clicked by hand.
- VoiceOver was not run on the warning sheet, the ▾ menu, or the upstream count.
- **Try Again** compares without the 20-second limit, so a comparison that truly hangs keeps trying until stopped.

A second bug-fix round took the next issues from daily use.

- A refresh no longer leaves one side of a file uncoloured, and a file too slow to highlight says so in its header (#49).
- After a send, Send to Agent stays disabled until there is something new: a draft, a reply, a reopen, or an edit. **Review › Send Again** repeats the latest round's prompt. When the agent answers a thread and leaves it open, the app says the agent answered rather than that it is waiting (#46).
- The toolbar is in three groups, and every item keeps one width: the session button shortens a long name in the middle, and its whole name is in the inspector. Each pane takes its size limits from its column alone (#48).
- Inline code in comments is drawn on a tinted, rounded background, as on GitHub (#45).
- **View › Wrap Lines** (⌥⌘L) wraps long lines to the width of their side, with continuation lines after the indent (#44).
- Claude Code 2.1.327 joined the tested range, since this round's live pushes ran on it.

The crash in #47, AppKit aborting a constraint-update loop in an idle window, was not reproduced, and its issue stays open as a watch item. Typing in the sidebar's filter changed the panes' size limits on every keystroke, through the same path as the crash. The pane fix in #48 removes that path, which is hardening, not a proven cause. The issue lists what was ruled out.

The second bug-fix round left these gaps open.

- The screen was locked for most of the round, so the toolbar, inspector, and comment renders are in process, without Liquid Glass. Still to check by hand:
  - the toolbar's groups and the session button's bezel, before and after a send, in light and dark;
  - nothing straddling the inspector's divider with it open, and its open and close animation;
  - a long session name drawn in the toolbar, and the narrow window's icon-only session button;
  - full screen on an ultrawide display;
  - the sidebar's type filter with several types chosen;
  - drag-selecting and copying across inline code and across wrapped lines;
  - live resizing with wrapping on, with a trackpad;
  - Review › Send Again and View › Wrap Lines from the menus.
- VoiceOver was not run on the waiting and answered texts, the header's highlighting note, inline code, or wrapped lines.
- Wrapping counts a wide character as two columns and anything else as one, so a line of unusual characters can break a little early or late. A row taller than 4,096 points, such as a long minified line wrapped, draws only the part near the viewport.
- With lines wrapped, fast scrolling through very tall rows, such as the long-lines sample's minified code, misses the frame budget in bursts of about 20 ms as each tile is drawn. A layout switch there costs about 34 ms.
- The frame-budget runs ran at load averages of 4 to 14 from other work on the machine (see [tech stack](docs/tech-stack.md#wrapped-lines)).

A bug-fix round after milestone 4 took the issues the user found in daily use.

- The diff's font face and size, in Settings and View › Bigger, Smaller, and Actual Size, with comment threads following the size (#17).
- A user's reply reopens an addressed or resolved thread, and the agent answers it as the latest message (#36).
- Approve closes a round with nothing more to do, tells the agent or only records it, and takes a review comment as its note (#37). A disabled Send or Approve is drawn plainly (#35).
- The changes since a round take comments on their new side, and removed lines, files back at the base, and a commit's diff say why they take none (#38).
- The toolbar's search field stays over the diff with the inspector open, and moves to the find bar in narrow windows (#34).
- Milestone 3's follow-ups: scratch folders removed at quit and abandoned ones at launch, alternates with colons, and rule 5's cost (#27).

It closed milestone 2's gap on a second round where the agent re-reads one thread: a live Haiku session answered the user's reply in round 2.

The bug-fix round left these gaps open.

- The app was rarely the active app while it was checked, because the user was at the machine, so most captures show an inactive window. The active-window tint of Send to Agent was seen once. Hovering with a real pointer, typing in the toolbar's search field, and the Settings pickers were not done by hand; the development driver called the same code.
- VoiceOver was not run on the new reasons, buttons, or menu items.
- The frame-budget runs at 20 and 32 points ran at load averages of 7 to 25 and need a rerun on a quiet machine. The long-lines sample misses more horizontal-fling frames at 32 points than at 12.
- At 32 points in a narrow window, a collapsed row's buttons can run past the right edge.
- Writing Tools are off in the comment field, because the system's button stayed behind when a thread moved. The user has not yet decided whether to keep that.
- A review comment cannot be written on an empty diff, so Approve With Note needs a diff with changes. Approving twice with nothing in between makes two approved rounds.

Milestone 4 left these gaps open.

- The screen was locked throughout, so no control was clicked or typed into by hand. That covers the layout and whitespace toggles, the search field, ⌘F, Escape, the find bar's buttons, the type filter menu, viewed checkboxes, commit rows, ⌃⌘], ⌃⌘[, and ⌃⌘0, and Show Diff. The development driver called the same code, and in-process renders were checked in light and dark.
- VoiceOver was not run. That covers the search announcements, the collapsed row's announcement, the Show Diff action, and the commit list.
- A too-large file's viewed mark is keyed to its byte count, so an edit that keeps the size keeps the mark.
- A range of more than 500 commits lists the newest 500. With git older than 2.40, a range's generated files are decided by the working tree's `.gitattributes`.
- On the 387 MB random-text case, a search peaks at 546 MB of footprint in Debug. Re-searching after a one-file edit there took 1.8 s of CPU against 7.6 s for the first search; on `edits:100000` it took about 20 ms against 240 ms.

Milestone 4 closed milestone 3's gap on issue #24: an untracked folder that replaces a deleted tracked file is listed, and is in the round's snapshot.

Milestone 3 left these gaps open.

- The screen was locked throughout, so the toolbar's session button and changes-since toggle, ⌥⌘R, and the session sheet were not clicked by hand. The development driver called the same code, and in-process renders were checked.
- Live push ran against real Claude Code 2.1.326 sessions in normal and manual permission modes. Sessions in bypass-permissions mode, sessions with their own `CLAUDE_CONFIG_DIR`, an untested Claude Code version, and a missing `claude` were covered only by unit tests.
- "Files changed after you last looked" was not seen end to end in the app, because a refresh lands within about 100 ms of an edit. The refresher's tracking is unit-tested.
- Rounds of hundreds of changed files, and a long agent run with "changes since" open, were not measured. The largest round measured had 23 files, at 18 ms.
- The real-history re-anchoring set was not replayed against rules 4 and 5. The synthetic sets were, with 0 wrong anchors.
- VoiceOver and light mode were not checked in the session sheet, the round history, or the changes-since banner.

Milestone 2 left these gaps open.

- The screen was locked throughout, so the hover `+`, the Review menu, the inspector in its pane, IME, undo, and VoiceOver in the comment field were not exercised by hand.
- Only working-tree and staged comparisons pin their base. Branch and pull request reviews are not pinned yet.
- A review whose base is gone cannot be re-pinned or closed in the app.
- The CLI under Claude Code's sandbox was not run.

Milestone 3 closed two of milestone 2's gaps: comments now follow renames, and interactive Claude Code sessions ran end to end through live push.

Milestone 1 left these gaps open.

- Very long lines still miss the frame budget on fast scrolls and sideways flings.
- VoiceOver reads rows near the viewport, but not beyond them, and cannot move by word.
- Nothing has run on macOS 26. All development and testing ran on macOS 27.
- Most benchmarks in the docs were taken while the machine was overloaded and need a clean rerun.

### Blockers

These open questions must be settled before the milestone they block.

| Before | Settle |
|---|---|
| Milestone 2 | Nothing open. |
| Milestone 3 | Nothing open. |
| Milestone 5 | Nothing open. |
| Milestone 6 | How PR contents are fetched, PRs without a local clone, comments in `git difftool`, pinning PR and branch reviews, and which session gets a PR review (see [base features](docs/base-features.md#open-questions) and [agentic features](docs/agentic-features.md#open-questions)). |

## Open questions

Each doc lists its own open questions.

## Spikes

| Spike | Result |
|---|---|
| Live push | One-click delivery works through Claude Code's session inbox socket, verified on v2.1.325 and again on v2.1.326 (see [agentic features](docs/agentic-features.md)). |
| Diff view | The diff view is a custom row-based view, not TextKit 2 (see [tech stack](docs/tech-stack.md)). |
| Inline threads | Comment threads are SwiftUI hosted in the custom view, and the 240 MB memory jump is an avoidable transient (see [tech stack](docs/tech-stack.md)). |
| Row identity | Live refresh and comment re-anchoring share one line-mapping mechanism, and a full refresh takes 43 ms at 7,200 lines (see [tech stack](docs/tech-stack.md)). |
| Tree-sitter | Highlighting uses our own thin wrapper over the C API, with 27 vendored grammars (see [tech stack](docs/tech-stack.md)). |
| MCP library | The MCP server is hand-rolled, not built on the official Swift SDK, and exposes four tools (see [agentic features](docs/agentic-features.md)). |
| Snapshots | A round records the diff the user last saw, in one object directory per review, and the repo is only ever read (see [agentic features](docs/agentic-features.md)). |

Spike reports and prototypes are in `nsillik-tmp/spikes/`, which is not tracked by git.

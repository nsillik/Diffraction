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

- The top section lists "All changes" followed by each commit in the range.
- Files are grouped by directory with compacted paths by default.
- A user preference switches to a full-depth directory tree.
- Each file shows its status and a "viewed" checkmark.

## Diff area

- All files appear in one continuous scroll with sticky file headers.
- A one-file-at-a-time mode may come later as a user preference.
- Diff colours have light, dark, and increased-contrast variants.
- Selection and sidebar icons follow the user's accent colour.

## Live updates

The diff updates automatically when the code changes, with no refresh banner.

- The view stays anchored on the line being read, so changes above it do not move the reader's place.
- An open comment composer survives, and its comment re-anchors (see [agentic features](agentic-features.md)).
- A comment whose lines were partly edited stays inline at the surviving lines, marked "changed".
- When the line being read is deleted, the next surviving row takes its place on screen and the cursor moves to it.
- A comment whose lines disappear is marked outdated and stays visible in the inspector.
- A file's "viewed" checkmark resets when the file changes after it was ticked.
- Each checkmark stores the file's content hash in the database, so the app can detect the change.
- The sidebar marks files that have just updated.

## Toolbar

| Position | Items |
|---|---|
| Leading | Sidebar toggle, and a title naming the comparison. |
| Centre | Layout switch, whitespace toggle, previous and next change. |
| Trailing | Search, inspector toggle, and "Send to agent". |

- "Send to agent" is the single prominent, tinted action.
- The centre group collapses into the system overflow menu when the window narrows.

## Adding a comment

There are three ways to start a comment on a line.

- A `+` that appears in the gutter on hover.
- Clicking a line number.
- A keyboard shortcut on the current line.

The draft review's comment count shows in the toolbar or inspector.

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
| `/` | Start a search. |
| `n` / `N` | Jump to the next or previous search result. |

Shift-arrow extends a range in standard mode.

## Open questions

- **Side-by-side cursor**: decide how the current line picks a side in side-by-side layout, since a comment anchors to one side.
- **Narrow windows**: decide when the sidebar auto-collapses and whether side-by-side falls back to unified.
- **Content insets**: sticky file headers sit under the toolbar's scroll edge effect, and text scrolls under the sidebar; decide insets so headers and the line-number gutter are not hidden under glass.
- **Touch**: the HIG added touch guidance for Macs with touch displays in October 2026; check target sizes once the views exist.

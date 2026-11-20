# Base Features

The base feature set is modelled on [Kaleidoscope](https://kaleidoscope.app/), narrowed to git and code review.
Diffraction is read-only: it never changes your working tree, index, or branches.
Fetching a PR and storing review snapshots do write git objects, and snapshots are kept outside the repo.

## Must-have (v1)

### Comparisons

- Working tree against HEAD, and staged changes.
- Untracked files that are not git-ignored appear in the working-tree comparison as added files, marked "untracked" in the sidebar.
- Untracked files are left out of the staged comparison.
- An untracked folder that took the place of a deleted tracked file is listed, file by file, beside the deletion. `git status` leaves it out, because the index still names the file (issue #24).
- A wholly untracked directory over 1,000 files or 20 MB is collapsed into one sidebar row, with its file count and size and a "Show files" option.
- Untracked directories that also hold tracked files, and single new files, are never collapsed.
- An untracked or changed file over 10 MB is shown as a row with its size, without its content.
- Nothing is dropped silently: collapsed directories stay visible, and the send sheet lists them.
- A single commit.
- Any two refs, including a branch against its merge-base.
- A PR by number or URL, resolved and fetched through `gh`.
- For any range, the combined diff plus stepping through individual commits.

### Text diff

- Side-by-side layout with aligned blocks.
- Unified layout.
- Syntax highlighting.
- Word-level highlights within changed lines.
- An ignore-whitespace toggle.
- Expandable context and collapsed unchanged regions.

### Image diff

Image diff matters mainly for snapshot-test images. Milestone 5 built it (see [user experience](ux.md#image-diff)).

- Two-Up: old and new next to each other with synced zoom and pan.
- Difference: changed pixels in red over both images greyed, with a box around the change.
- Split: one image with a draggable divider, old on the left and new on the right.
- One-Up: toggle between old and new in place.
- A summary of what changed: the share or count of pixels, and the changed area's box.

### Navigation and search

- A sidebar of changed files with status, and "viewed" checkmarks.
- Sidebar files grouped by directory, with a preference for a full-depth tree.
- All files in one continuous scroll with sticky file headers.
- Keyboard navigation between changes and between files, with standard and vim-style keys.
- Filter the file list by path and by file type. The filter applies to the sidebar, not the diff.
- One search across the whole changeset: ⌘F and `/` search the whole diff, matches highlight in the scroll, `n`/`N` and ⌘G step through them, and the sidebar shows match counts per file (see [user experience](ux.md#search)). If this does not hold up in use, a find limited to one file can be added.
- Generated files and lockfiles, such as `package-lock.json`, `Package.resolved`, and files marked `linguist-generated` in `.gitattributes`, are collapsed to one row with their counts and a "Show diff" button. They stay in the sidebar and count as changed (see [user experience](ux.md#generated-files)).

### Entry points

- CLI launcher, such as `diffraction .` and `diffraction main..feature`.
- A `diffraction://` URL scheme that opens a specific diff or comment.
- Registration as a `git difftool`. The CLI blocks until the window closes, because git waits for each file and, with `--dir-diff`, deletes its temporary directories when the tool exits.
- A bare app launch opens a repo and shows working tree against HEAD.

### Windows and refresh

- One window per comparison, with native macOS window tabbing.
- Live refresh when the working tree or refs change.

## Nice-to-have

- Fluid layout (unpadded side-by-side with connectors).
- File history: step through one file's revisions.
- Blame.
- Case and regex text filters.
- An in-app repo and ref picker.
- A one-file-at-a-time mode as an alternative to continuous scroll.

The layout and interaction design is in [user experience](ux.md).

## Open questions

- **`git difftool` and comments**: difftool hands over file pairs without repo context, so decide whether comments work there.
- **Very large changesets**: decide the behaviour beyond generated files.
- **PR contents**: `gh pr diff` returns a patch without full files, so highlighting and expanded context need the PR's commits locally; decide how they are fetched.
- **PRs without a local clone**: decide whether a PR can be opened for a repo that is not cloned locally.

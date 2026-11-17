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
| 4 | Complete the viewer | Unified layout, word-level highlights, whitespace toggle, expandable context, viewed marks, all search, per-commit stepping, staged comparison, full-depth tree preference. | Use every text-diff must-have. |
| 5 | Entry points | PR opening, the full URL scheme, `git difftool`, multiple windows. | Open anything from anywhere. |
| 6 | Image diff | All four image comparison modes. | Review snapshot images. |

The viewer is deliberately incomplete until milestone 4.

### Status

| Milestone | State |
|---|---|
| 0 | Done on 2026-11-15. |
| 1 | Done on 2026-11-15. |
| 2 | Done on 2026-11-15. |
| 3 | In progress. Live push to the session that launched the review, rounds with snapshots, and changes since the last round are done. |
| 4 to 6 | Not started. |

Milestone 1 also delivered two things planned for later milestones.

- The staged comparison works, from the URL scheme and from `diffraction --staged`.
- The CLI opens a commit or range, as `diffraction [path] [revision]`.

Milestone 2 left these gaps open.

- The screen was locked throughout, so the hover `+`, the Review menu, the inspector in its pane, IME, undo, and VoiceOver in the comment field were not exercised by hand.
- Renames are not followed: a comment whose path leaves the diff goes outdated.
- Only working-tree and staged comparisons pin their base. Branch and pull request reviews are not pinned yet.
- A review whose base is gone cannot be re-pinned or closed in the app.
- The CLI under Claude Code's sandbox, and a second round where the agent re-reads one thread, were not run. Interactive Claude Code sessions ran in milestone 3, through live push.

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

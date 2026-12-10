# Diffraction

Diffraction is a native macOS git diff viewer for reviewing agent-written code.
See [PLAN.md](PLAN.md) for the plan and [docs/](docs/) for the design.

Milestone 2 is done: comment in the diff, then send the review to your agent.
Milestone 3 is done: Send to Agent pushes the prompt into the Claude Code session that opened the window, each send records the diff you sent, and you can see what changed since.
Milestone 4 is done: unified layout, word highlights, hiding whitespace, expandable context, one search across the diff, and a sidebar with counts, filters, viewed marks, a full tree, and commit stepping. Generated files and lockfiles are collapsed.
After milestone 4, a bug-fix round added the diff's font and size, Approve, comments in the changes since a round, and fixes from daily use.
A second bug-fix round added line wrapping, Review › Send Again, inline code drawn as on GitHub, and a steadier toolbar.
A third bug-fix round added limits that keep the changes since a round from hanging, a warning before sending with unsaved comments, Mark as Reviewed, remembering the changes since a round, and leaving upstream changes out after a rebase.
Milestone 5 is done: image files open in Two-Up, One-Up, Difference, and Split, with a summary of what changed.
Send to Agent also pushes to Codex CLI sessions (issue #87).

## Requirements

- macOS 26 or later.
- Xcode 27.1 or later.
- [mise](https://mise.jdx.dev), which installs the pinned Tuist version from `mise.toml`.

## Set up

Run these once in a fresh clone.

```sh
mise trust
mise install
mise exec -- tuist install
mise exec -- tuist generate --no-open
```

Run `tuist generate` again after adding or removing source files, or after changing `Project.swift`.
Run `tuist install` again after changing `Tuist/Package.swift`.

## Build

```sh
xcodebuild -workspace Diffraction.xcworkspace -scheme Diffraction \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build
```

The app is at `build/DerivedData/Build/Products/Debug/Diffraction.app`.
The CLI is inside it, at `Diffraction.app/Contents/Helpers/diffraction`.

To check for warnings, add `-resultBundlePath build/build.xcresult` and read the counts:

```sh
xcrun xcresulttool get build-results --path build/build.xcresult
```

Do not pass `SWIFT_TREAT_WARNINGS_AS_ERRORS` on the command line.
It reaches the external packages, which Tuist builds with warnings suppressed, and the build fails.

### Build numbers

Every build of the app gets a new build number, `YYYYMMDDNNN`, where `NNN` counts that day's builds from `001`.
The fourth build on 19 November 2026 is `20261119004`, and `diffraction --version` shows it.

A build in a linked git worktree is numbered `0.YYYYMMDDNNN` instead, so it sorts below every build from the main checkout.
macOS opens the copy of an app with the highest build number, so a test build could otherwise replace the app you use every day, and open your real review store.

- `scripts/stamp-build-number.py` writes the number into the built app's `Info.plist`, so nothing generated is committed.
- The date is local, and test builds count.
- All worktrees on a Mac share the count, which is kept in `~/Library/Application Support/dev.diffraction.build-numbers`.
- A day's 1,000th build fails, because a fourth digit would break the sort order.

To count in another folder, such as while changing the script, add `DIFFRACTION_BUILD_NUMBERS=<folder>` to the `xcodebuild` command.
Test the script with `python3 -I scripts/tests/test_stamp_build_number.py`.

## Publish a release

The [release workflow](.github/workflows/release.yml) runs when you push a new `vMAJOR.MINOR.PATCH` tag.
It takes the app version from the tag, builds for Apple silicon, and signs the app and its bundled CLI.
Once Apple notarizes the app, the workflow staples and verifies the ticket and publishes `Diffraction-vMAJOR.MINOR.PATCH-macOS-arm64.zip` with generated GitHub release notes.
To install, unzip the download and move `Diffraction.app` to Applications. The release requires an Apple silicon Mac running macOS 26 or later.

In GitHub, open **Settings → Environments → release** and add these environment secrets. The environment allows tags matching `v*`.

| Secret | Value |
| --- | --- |
| `APPLE_DEVELOPER_ID_P12_BASE64` | A password-protected **Developer ID Application** certificate and private key exported together from Keychain Access as a `.p12`. Encode the file with `base64 -i /path/to/DeveloperID.p12`. |
| `APPLE_DEVELOPER_ID_P12_PASSWORD` | The password set when exporting the `.p12`. |
| `APPLE_NOTARY_KEY_BASE64` | The private key for an App Store Connect **team API key**. Encode the `.p8` file with `base64 -i /path/to/AuthKey.p8`. |
| `APPLE_NOTARY_KEY_ID` | The Key ID for that team API key. |
| `APPLE_NOTARY_ISSUER` | The Issuer ID shown with the team keys in App Store Connect. |

Once the workflow is on GitHub, tag the commit you want to ship and push the tag.

```sh
git tag -a v0.1.0 -m "Diffraction 0.1.0"
git push origin v0.1.0
```

## Test

```sh
xcodebuild test -workspace Diffraction.xcworkspace -scheme Diffraction \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData
```

The Git tests create real repositories in temporary folders and ignore your git config.

## Run

Open the app with no repository, and it offers to open one:

```sh
open build/DerivedData/Build/Products/Debug/Diffraction.app
```

Or run the CLI in a repository:

```sh
build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/Helpers/diffraction .
```

The CLI opens the app that contains it, and launches it if needed.
Running it again for the same repository and comparison focuses the existing window.

The CLI also opens commits, ranges, and staged changes, in git's own revision syntax:

```sh
diffraction main..feature        # feature against main
diffraction main...feature       # feature against its merge base with main
diffraction HEAD~1               # one commit against its parent
diffraction ../other a1b2c3d     # a commit in another repository
diffraction --staged             # the index against HEAD
diffraction --rev main           # a revision named like a file or folder here
```

Run `diffraction --help` for the details.

## Use a throwaway review store

The app keeps reviews in `~/Library/Application Support/Diffraction/diffraction.sqlite`, and the CLI and `diffraction mcp` use the same file.
Set `DIFFRACTION_STORE` to a folder to use another store instead, such as while developing:

```sh
DIFFRACTION_STORE="$PWD/nsillik-tmp/store" \
  build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/MacOS/Diffraction -DiffractionSample sample
```

Only the app creates and migrates the database, so launch the app once with the variable before using the CLI with it.

## Develop live push safely

Send to Agent writes into running Claude Code and Codex sessions. `claude agents --json` lists every Claude Code session you have open, and the app finds every Codex TUI session too.
While developing, open the app only on a throwaway repository, and set `DIFFRACTION_PUSH_ROOT` to the folder that holds it.
The app then refuses to push to any session working outside that folder, and copies the prompt instead:

```sh
DIFFRACTION_STORE="$PWD/nsillik-tmp/store" DIFFRACTION_PUSH_ROOT="$PWD/nsillik-tmp/push" \
  build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/MacOS/Diffraction
```

Launch the app this way before running `diffraction`, so the URL reaches this instance and its variables apply.
If another copy of the app is running, such as one you use every day, a URL can reach that copy instead. Add `-DiffractionOpen <path>` to open a repository at launch without a URL, and `-DiffractionRevision <rev>` to open a commit or range there.
Run the CLI with `CLAUDE_CODE_SESSION_ID`, `CLAUDE_CODE_MESSAGING_SOCKET`, and `CODEX_THREAD_ID` unset, unless it runs inside a throwaway session, or the review is tied to the session you run it from.

To try Codex the way it usually runs, on its shared background server, start a plain `codex` in the throwaway repository, and point the repository's own `.codex/config.toml` at the development CLI and store, rather than editing `~/.codex/config.toml`:

```sh
S="$PWD/nsillik-tmp/store" CLI="$PWD/build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/Helpers/diffraction"
mkdir -p nsillik-tmp/push/repo/.codex && printf '[mcp_servers.diffraction]\ncommand = "%s"\nargs = ["mcp"]\nenv = { DIFFRACTION_STORE = "%s" }\n' "$CLI" "$S" \
  > nsillik-tmp/push/repo/.codex/config.toml
cd nsillik-tmp/push/repo && codex
```

Codex reads a repository's `.codex/config.toml` once you trust the folder, which adds it to `~/.codex/config.toml`. Any `-c` option makes Codex run the session in its own process instead of on the background server. Shell commands on the background server get the server's environment, not your shell's, so give them absolute paths and `DIFFRACTION_STORE` explicitly.

## Run against a sample document

The app can show a sample document without running git, for development and measurements.
Pass `-DiffractionSample` with a value, or set `DIFFRACTION_SAMPLE`:

```sh
build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/MacOS/Diffraction -DiffractionSample sample
```

| Value | Document |
|---|---|
| `sample` | The small recorded diff in `Sources/Git/Diff/Sample`. |
| `synthetic:<lines>` | A generated diff of about that many lines, such as `synthetic:100000`. |
| `edits:<lines>` | Like `synthetic`, but every changed line is a small edit of the one it replaces, so each has word-level highlights. |
| `long` | One generated file of very long lines. |

A bare launch then opens one window for the sample, and highlighting uses the preview highlighter.

Two more arguments work with a sample:

- `-DiffractionBenchmark <file.json>` measures the diff view in a floating window, writes the results, and quits. Use a Release build and an otherwise idle machine.
  Add `-DiffractionLayout unified` to measure the unified layout, `-DiffFontSize 24` to measure another text size, and `-DiffWrapLines YES` to measure wrapped lines. Values on the command line are read but never saved.
- `-DiffractionDrive "<steps>"` sends real key and mouse events to the window and captures screenshots. The steps are listed in `Sources/App/Development/DevelopmentDriver.swift`. `snap:` renders the window in process, which works while the screen is locked.

Comments made on a sample go to a store in the temporary folder, unless `DIFFRACTION_STORE` names one.

## Put the CLI on PATH

In the app, choose **Diffraction › Install Command Line Tool…**.
It links `~/.local/bin/diffraction` to the CLI inside the app, and says if `~/.local/bin` is not on your `PATH`.

For a development build, link it yourself:

```sh
mkdir -p ~/.local/bin
ln -sf "$PWD/build/DerivedData/Build/Products/Debug/Diffraction.app/Contents/Helpers/diffraction" ~/.local/bin/diffraction
```

If `~/.local/bin` is not on your `PATH`, add this line to your shell profile:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

## Layout

| Path | Contents |
|---|---|
| `Sources/Git` | Running git, finding tools, locating repositories, listing changes, and the diff model (see [diff model](docs/diff-model.md)). No UI. |
| `Sources/ReviewStore` | The review database and the review object folders (see [tech stack](docs/tech-stack.md#cross-process-changes)), the `diffraction://` URL format, and CLI handoff tokens. No UI. |
| `Sources/Highlighting` | Syntax highlighting results and the highlighter. No UI. |
| `Sources/DiffViewer` | UI only: the diff view and its model (see [tech stack](docs/tech-stack.md#diff-view)), including views placed among the rows. |
| `Sources/ReviewUI` | Comment threads, the composer, and the Markdown renderer (see [agentic features](docs/agentic-features.md#markdown)). |
| `Packages/Grammars` | Tree-sitter core and grammars, vendored as C by `scripts/vendor-grammars.py` (see [its README](Packages/Grammars/README.md)). |
| `Sources/App` | The SwiftUI app: windows, the trust prompt, and settings. `Development` holds the sample launch, the benchmark hook, and the event driver. |
| `Sources/CLI` | The `diffraction` command. It links Git and ReviewStore, never DiffViewer. |
| `Tests/` | Unit tests for each module, plus app tests hosted by the app. |

## Set up Claude Code

```sh
diffraction setup claude            # shows the changes, then asks
diffraction setup claude --dry-run  # shows the changes only
```

It registers the `diffraction` MCP server for all your projects and allows its tools, so Claude Code does not ask each time. Restart running sessions afterwards.
In development, run it with a temporary `HOME` and no `CLAUDE_CONFIG_DIR`, so your own Claude Code configuration is untouched:

```sh
env -u CLAUDE_CONFIG_DIR HOME="$PWD/nsillik-tmp/home" diffraction setup claude --yes
```

## Set up Codex

```sh
diffraction setup codex            # shows the changes, then asks
diffraction setup codex --dry-run  # shows the changes only
```

It registers the `diffraction` MCP server with `codex mcp add`, and writes `~/.codex/rules/diffraction.rules`, which lets the review commands run outside Codex's sandbox, since the sandbox cannot write the review store. A registration you already made with the same command counts as done. Restart running sessions afterwards.
In development, run it with a temporary `HOME` and `CODEX_HOME`, so your own Codex configuration is untouched:

```sh
mkdir -p nsillik-tmp/codex-home && HOME="$PWD/nsillik-tmp/home" CODEX_HOME="$PWD/nsillik-tmp/codex-home" diffraction setup codex --yes
```

## Reviews from the command line

The CLI reads and answers reviews, for agents and scripts, and serves them to Claude Code and Codex over MCP:

```sh
diffraction review show [r2] [--json]       # a review with every thread and its code
diffraction review list [--all] [--json]    # reviews with open comments
diffraction thread show c3 [--json]         # one thread
diffraction reply c3 [--addressed] "Done."  # a reply; - reads standard input
diffraction addressed c3 c4                 # mark comments addressed
diffraction mcp                             # the MCP server, over standard input and output
```

They use the same store as the app, including `DIFFRACTION_STORE`, and need the app to have created it.

## Logs

The app logs window and launch decisions under the `dev.diffraction.Diffraction` subsystem:

```sh
/usr/bin/log show --last 5m --info --predicate 'subsystem == "dev.diffraction.Diffraction"'
```

When the main thread stops answering for 2 seconds, the app logs a fault under the `watchdog` category that names what it was doing, and logs again when it recovers.
If the app is quit while hung, the next launch says so and offers the `log show` command for that time:

```sh
/usr/bin/log show --last 1d --predicate 'subsystem == "dev.diffraction.Diffraction" AND category == "watchdog"'
```

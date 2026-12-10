# Diffraction

**A native macOS diff viewer for reviewing agent-written code.**

Open a Git comparison, comment in the diff, and send the review back to your coding session. Built in Swift and SwiftUI.

![Side-by-side Swift diff in Diffraction, with word-level highlights](docs/screenshots/review.png)

## Review a diff

- **Read.** Switch between side-by-side and unified diffs. Search across files, expand context, and hide whitespace changes.
- **Comment.** Click a line number to start a Markdown thread. Leave feedback on a line, a range, a whole file, or the review itself.
- **Send.** Use **Send to Agent** to deliver the review to a running Claude Code or Codex session, or copy it as a prompt.

![An inline review comment in a unified diff in dark mode](docs/screenshots/comment.png)

Light and dark themes, keyboard navigation, and image comparisons for changes to screenshots and other assets.

## See what changed since your review

Diffraction saves a snapshot of the diff when you send a review. Use **Show Changes Since Last Round** to see what the agent changed after your feedback. Read replies in their threads and resolve them when you’re satisfied.

## Try it

**Apple silicon · macOS 26 or later.** Signed and notarized downloads will appear on [GitHub Releases](https://github.com/nsillik/Diffraction/releases). Unzip the archive, move `Diffraction.app` to Applications, and open it.

Choose **Diffraction › Install Command Line Tool…**, then try these commands from a Git repository.

```sh
diffraction .
diffraction main...HEAD
diffraction --staged
```

To connect Claude Code or Codex, run `diffraction setup claude` or `diffraction setup codex`, then restart that agent’s sessions.

To build from source, use Xcode 27.1 or later and [mise](https://mise.jdx.dev).

```sh
mise trust
mise install
mise exec -- tuist install
mise exec -- tuist generate --no-open
xcodebuild -workspace Diffraction.xcworkspace -scheme Diffraction \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/Diffraction.app
```

[Keyboard shortcuts](docs/ux.md#keyboard) · [Agent integration](docs/agentic-features.md) · [Project plan](PLAN.md)

## License

Diffraction is free software under the [GNU General Public License, version 3 or later](LICENSE). Third-party components retain their own licenses. [Swift package notices](Resources/SwiftPackageNotices.txt) · [Grammar acknowledgements](Packages/Grammars/Acknowledgements.md)

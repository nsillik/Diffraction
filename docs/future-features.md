# Future Features

These ideas are deferred past v1.
Nice-to-haves for the base viewer are listed in [base features](base-features.md).

## Planned directions

### Review guides

An agent annotates a diff with a guide that orients a reviewer.
The guide could explain the change, suggest a reading order, and flag the risky parts.
This also helps other human reviewers, not just the author.
This idea deserves its own design pass.

### Full GitHub PR integration

- Show existing GitHub review comments in the diff.
- Publish Diffraction comments back to the PR.

### Embedded agent

The app hosts an agent session through Agent Client Protocol.
This gives non-Claude agents a first-class push path.

### Richer comments

Comments render Markdown in v1 (see [agentic features](agentic-features.md#markdown)). These go further.

- Syntax colouring inside fenced code blocks.
- Images in comments, loaded only from the review's own object folder.
- Suggested replacements, like GitHub suggestions.
- Severity, such as blocking versus nit.
- Region comments on image diffs.

### Distribution

- Onboarding and an update mechanism for other users.

## Ruled out

These Kaleidoscope features are out of scope.

- Three-way merge and conflict resolution.
- Exporting a diff as a patch, HTML, or PDF.
- Diffing non-text documents such as PDFs.
- Ad hoc comparison of clipboard contents or arbitrary files.
- Folder comparison outside git.

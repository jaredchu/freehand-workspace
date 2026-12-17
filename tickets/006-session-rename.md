# FW-006 · Rename a session from the sidebar

**Status:** Completed in source (unreleased) · [Backlog](README.md) · v0.2.0 target

Give a saved conversation a meaningful name without opening a terminal. Use
Freehand's own `session.json` title, not a Workspace-only alias.

## Acceptance criteria

- [x] Right-click a listed session, choose **Rename…**, edit inline and press
  Return to save. Escape cancels without writing. No rename on unidentified tabs.
- [x] The new title appears in the sidebar, search, history and matching terminal
  headers and tabs, without starting, stopping or sending input to a terminal.
- [x] Keep the session ID, journal, other metadata, selection and tab identity.
  Renaming one of two sessions with the same title affects only that session.
- [x] Reject blank or unsafe titles and stale, malformed or linked metadata.
  Report a failed save without publishing the proposed title.
- [x] Confirm persistence on refresh, including a previously untitled session.

## Outcome and verification

Implemented in the working tree, not in the v0.1.0 release. See the
[guide](../docs/guide.md#local-sessions) for the workflow.

- [Core tests](../Tests/FreehandCoreTests/SessionRenameTests.swift): title-only
  changes, untitled sessions, concurrent updates, links and invalid inputs.
- [Session tests](../Tests/FreehandWorkspaceTests/SessionSyncTests.swift) and
  [terminal tests](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift):
  duplicate titles, search, failure handling, stale scans, stable tab identity
  and no process restart or input. All 131 Swift tests passed.
- Native fixture: right-click → Rename… on an older page of a 64-message history.
  Escape canceled, Return saved and the header updated without changing the page
  or selection. Freehand 0.1.5 `session.info` read the saved title.

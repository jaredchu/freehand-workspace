# FW-004 · Reopen previous sessions

**Status:** Released in [v0.2.0](README.md#released-in-v020) (source only) · Original target: v0.4.0

After quitting or updating Workspace, I want a short list of sessions I can
resume without searching across projects. This restores references, not running
processes, terminal contents or unsent input.

## Acceptance criteria

- [x] On confirmed quit, remember only stable references to open resumed sessions,
  scoped to the current `FREEHAND_HOME`. Do not infer identity from a title or a
  newly discovered tab. Canceling quit does not replace the saved list.
- [x] Relaunch after quitting with two resumed tabs. Show a dismissible list of
  both valid sessions and start **zero** processes. No list appears in another home.
- [x] Selecting one session explicitly uses the existing [Resume Here](../docs/guide.md#local-sessions)
  checks. Start at most one terminal; the other session stays unopened.
- [x] Revalidate references against the current catalog. Exclude hidden projects
  and skip deleted, moved or ambiguous entries. Never resume a same-title substitute.
- [x] Dismissing the list clears the saved offer without deleting any session.

## Outcome and verification

[PreviousSessions](../Sources/FreehandWorkspace/PreviousSessions.swift) saves
references on accepted quit, not terminal state. See the [guide](../docs/guide.md#reopen-previous-sessions).

- All 152 Swift tests passed. [Launch tests](../Tests/FreehandWorkspaceTests/DirectLaunchTests.swift)
  cover canceling quit, separate homes, both resume checks, duplicate clicks,
  dismissal, hidden or moved projects, unavailable metadata, folder replacement
  and visibility changes before commit. [Sync tests](../Tests/FreehandWorkspaceTests/SessionSyncTests.swift)
  verify that even a discovered new-session ID is not saved.
- Native check with two process launches, a disposable preferences suite and
  two same-title sessions: confirmed quit saved both. On relaunch the menu
  offered both IDs and started nothing. Choosing one started exactly that ID
  and selected the right row. Dismissal preserved both sessions and the live tab.

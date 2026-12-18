# FW-008 · Resume in one click after exit

**Status:** Released in the [v0.3.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.3.0). See [FW-009](009-activity-switcher.md).

In v0.2.0, Ctrl+D leaves an ended terminal in front of the conversation. The user
must click **Back to History** before **Resume Here** becomes available.

## Interaction

- When Freehand exits cleanly in the foreground, show the same conversation's
  latest History with **Resume Here** ready. No ended tab or close action.
  React to the process exiting, not the keystroke: Ctrl+D can also edit input
  or go to a [project shell](007-project-terminal.md).
- A background exit removes only that live entry. Do not change the current
  conversation, draft, reading position or keyboard focus.
- History contains saved messages, not the full terminal scrollback. Release
  the terminal on clean exit. For a failed exit, show the reason inline and
  offer **Resume Here** when eligible, without requiring dismissal first.
- Keep any live project shell reachable, including a hidden one. Do not stop
  it, transfer it to another conversation or block resuming solely because
  that shell exists. Keep the existing End Terminal and Quit confirmations.

## Acceptance checks

1. Resume a saved conversation, exit with Ctrl+D and resume it again with one
   click. Repeat without accumulating ended entries or duplicate processes.
   Never auto-launch. Preserve the normal resume checks and reservations.
2. Exit a new session during discovery. Finish syncing the catalog. Show its
   saved conversation only if uniquely matched and visible. If no reliable
   match exists, let the user choose; never guess the newest session.
3. Exercise background exit, failed launch, Stop, a running shell and Quit
   with isolated fixtures. Late exit callbacks must not affect a newer run.

## Implementation and verification

- [EmbeddedTerminal.swift](../Sources/FreehandWorkspace/EmbeddedTerminal.swift):
  `childEnded` removes the tab and releases its view as soon as the child is
  reaped. A foreground exit sets `ExitReturn`; any navigation clears it, so a
  background exit or late result never moves the selection. New sessions keep
  only a view-less `FinishingSession` for the bounded final looks, and the return
  waits until they end: confirmed and unique gives the conversation, anything
  else gives none. An unexpected exit or launch failure sets `ExitFailure`.
  Stop, Quit and a status-0 exit do not. Each run has a unique `serial`, so
  callbacks, sync results and shells never cross runs of one session ID.
- [LocalWorkspace.swift](../Sources/FreehandWorkspace/LocalWorkspace.swift)
  reloads the list on every exit. For a new session it returns after a catalog refresh
  (shown only if visible, and for a new session only under its launch folder)
  and shows the failure inline. When a new session can't be identified, it says
  so in the empty detail pane.
- [ProjectShell.swift](../Sources/FreehandWorkspace/ProjectShell.swift) and
  [SessionTerminalDetail.swift](../Sources/FreehandWorkspace/SessionTerminalDetail.swift):
  a live shell outlives its Freehand on its own (`owner` nil). It is shown alone
  with End Terminal… and the existing confirmation, included in Quit, and removed
  when it ends. A rerun of the same conversation never adopts it.
- December 17: all 177 Swift tests passed (131 Workspace, 46 Core). Real-PTY
  coverage:
  - repeated one-click resume through both checks without ended entries;
  - fast same-ID relaunch with late exit callbacks from the earlier run;
  - release of the ended view;
  - background, failed (nonzero and code 7) and stopped exits;
  - new-session exit with unique, ambiguous, hidden and no-baseline matches;
  - lone and hidden shells, and Quit with a lone shell.

  See [ActivityTests](../Tests/FreehandWorkspaceTests/ActivityTests.swift),
  [EmbeddedTerminalTests](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift),
  [DirectLaunchTests](../Tests/FreehandWorkspaceTests/DirectLaunchTests.swift)
  and [SessionSyncTests](../Tests/FreehandWorkspaceTests/SessionSyncTests.swift).
- A native SwiftUI fixture using a disposable home and a synthetic Freehand
  reproduced the retained terminal before the change. Three **Resume Here**
  clicks and Ctrl+D exits then each left zero entries and the same row selected.
  A session whose metadata appeared only on exit resumed by its correct ID.
  A background exit preserved focus. The inline error was not visually checked.
- December 17 review repairs:
  - If the exiting Freehand's shell is the only pane shown (compact width) or has
    the keyboard, `childEnded` keeps that shell in front on its own, with its draft,
    instead of returning to History. The exit is still reported.
  - A resumed conversation missing from the current listing (a Refresh skipped it
    during a metadata rewrite) keeps its cancellable return until a catalog committed
    after the exit (`ExitReturn.step`); only then, if still not listed, the user chooses.
  - An open History is keyed without its title and journal time, so the automatic
    reload after another terminal's exit keeps its page and Find; an explicit Refresh,
    or changed ID, folder, project, flag or directory, reloads it.
  - All 184 Swift tests passed (138 Workspace, 46 Core), including compact owner exit
    with a shell draft, a growing journal behind an older page and the resumed return
    wait (transient omission, hiding, intervening navigation).
  - A SwiftUI fixture verified that a session skipped during a metadata rewrite
    returned to History once readable at exit. After fixing outgoing pane teardown,
    ten compact handoffs retained the running shell view and keyboard focus.
    All 185 tests passed with the new host-transfer regression.
- December 18 follow-up (after Build 10): if an automatic reload omits the
  displayed History, keep the view mounted but hidden, disabled and out of
  accessibility while checking again. Retry after 1, 2, 4, 8 and 16 seconds
  at most; other catalog reads also count. Navigation, hiding, a different
  folder, an unsuccessful discovery, or continued absence after an explicit
  Refresh or the last retry drops the held preview.
  - An isolated native check opened an older page of a 90-message journal,
    used Find, scrolled, then made the metadata unreadable during another
    session’s exit. Recovery kept the same scroll view, offset and query;
    the field regained focus when the window still held the keyboard.

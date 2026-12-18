# FW-009 · Replace terminal tabs with an Activity switcher

**Status:** Released in the [v0.3.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.3.0). See [FW-008](008-resume-after-exit.md). Independent source review passed.

The sidebar already selects conversations. The v0.2.0 bottom tab strip repeats that
navigation and leaves ended terminals for the user to close. Keep concurrent
sessions, but give the space back to the conversation.

## Interaction

- Replace the strip and the existing sidebar footer terminal menu with one
  compact **Activity** control in the window toolbar. Hide it when nothing is
  active. Example: **3 live · 1 running · 1 unread**.
- Open it to see unread conversations first, then working and idle sessions.
  Show project, title and status; distinguish identical titles. Include
  stopping processes and still-running project shells without counting a
  shell as a live Freehand conversation. Remove finished entries automatically.
- Choose an item to focus it without clearing sidebar search. Offer **Jump to
  Oldest Unread** (⇧⌘U) directly when there is unread work. Opening the menu
  alone never marks a conversation read.
- Move the strip's **History** action into the conversation header. Let the
  user switch between **History** and **Live** without stopping or restarting
  Freehand. Keep **Resume Here** for saved, inactive conversations.

## Acceptance checks

1. Switch among concurrent sessions with the sidebar collapsed, filtered or
   the project hidden. Keep live processes reachable without revealing hidden
   project paths or restoring hidden rows. Include a new session with no ID.
2. Check unread order, duplicate titles, keyboard navigation, pinned History,
   draft preservation and shell focus. Switching never launches a process.
3. Exit Freehand while its shell runs. The shell stays accessible. Once the
   last process exits, no empty strip, switcher or cleanup action remains.

## Implementation and verification

- [Activity.swift](../Sources/FreehandWorkspace/Activity.swift) builds the
  entries and summary from the controller's tabs and shells. Order: unread
  (oldest first), working, idle, stopping, then live shells, which are counted
  separately. Identical titles get a short session ID or an ordinal, and labels
  hold no paths. `ActivityControl` sits in the top control bar of
  [Workspace.swift](../Sources/FreehandWorkspace/Workspace.swift)'s split view,
  so it stays visible with the sidebar collapsed. It is hidden while nothing
  runs and fits its label to the width. The Workspace menu repeats the entries.
- Choosing an entry uses the sidebar's selection path and keeps search. A lone
  shell opens on its own. Jump to Oldest Unread (⇧⌘U) leads the menu.
- The tab strip (`TerminalTabs`) and the footer terminal menu are removed. A
  `HistoryLiveSwitch` in the terminal and History headers replaces the strip's
  History action and Show Terminal. `ShellStopPrompt` moved to the detail column,
  so End Terminal… still asks.
- December 17: all 177 Swift tests passed (131 Workspace, 46 Core).
  [ActivityTests](../Tests/FreehandWorkspaceTests/ActivityTests.swift) cover:
  - order, distinctions, path-free labels and side-effect-free listing;
  - Stop and exits leaving nothing behind;
  - shell entries.

  [SessionSyncTests](../Tests/FreehandWorkspaceTests/SessionSyncTests.swift) check
  a new session under a hidden parent alias stays reachable without its path.
  [EmbeddedTerminalTests](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift)
  check that a shell outliving its Freehand appears in Activity.
- An isolated native SwiftUI fixture switched History → Live without a relaunch,
  then verified Activity selection and focus for a standalone shell, a new run of
  the same conversation and a hidden project's shell at compact width. Activity
  choices used the Workspace command handler. Menu tracking with the sidebar
  collapsed, keyboard-only navigation and VoiceOver remain manual checks.
- December 17 review repairs:
  - Activity and ⇧⌘U make a one-time, run-scoped focus request, so the chosen
    terminal or shell takes the keyboard from the sidebar search field (keeping the
    query); passive switches still leave a text field alone.
  - `ResumeController.choose` validates the entry before navigating, so an entry that
    ended after the menu was built switches nothing and marks nothing read.
  - **shown** comes from the panes the detail view reports (`DisplayedPanes`), not
    from the selection alone.
  - A colliding six-character ID suffix extends to `HHMMSS-xxxxxx`, then the full ID.
  - Stop and Quit name a new session by project, title and that distinction, never
    its folder. Help and guide text now say conversation, live terminal or Activity.
  - All 184 Swift tests passed (138 Workspace, 46 Core), including an active field
    editor with a different target PTY, a stale ended shell, the colliding-ID fixture
    and hidden-project Stop and Quit text.
  - Native follow-up: switching through the Activity command handler took focus
    from an active search field and kept its text. In a compact shell-only pane,
    only the shell was marked shown. The shell remained attached and focused
    when Freehand exited. All 185 tests passed after the host-transfer fix.
- December 18 follow-up (after Build 10): a shell stays listed but disabled
  while stopping. `selectShell` rejects stale menu choices before changing
  selection or focus. A pending focus request for a stopping shell must not
  fall through to Freehand. An isolated split-window check dispatched the
  stale action while a shell job drained. The active conversation kept the
  keyboard. This exercised the command handler, not menu tracking.
- December 18: independent review identified a second focus issue. With the
  current conversation’s shell hidden and search focused, Activity reselected
  the conversation and briefly focused Freehand. If the shell exited before
  appearing, Freehand kept the keyboard. Shell selection now skips that
  refocus. Explicit conversation selection still focuses Freehand.
  - `testChoosingSelectedOwnersHiddenShellNeverFocusesFreehand` checks a live
    attachment and a shell that exits while detached. It fails without the fix.
  - A native split-window check traced one transfer to Freehand on each path
    before the fix and zero after. With an exit callback delivered before
    attachment, search kept its text and focus. Otherwise the shell received
    focus. The check dispatched the Activity action directly.
  - Independent source review confirmed this repair and identified a different
    ordering when the shell survives but its Freehand owner exits.
- December 18: while viewing B with search focused, choosing A’s hidden shell
  could return to A’s History if A exited before the shell appeared. A native
  window reproduced this by dispatching the Activity action just before
  delivering A’s real exit callback. The shell survived but needed a second
  choice. This controls callback order, not normal menu timing or frequency.
  - `childEnded` now keeps the exact running shell selected in Activity and
    carries its one-time focus request to the standalone pane. Hiding it or
    navigating away cancels the request. An explicit choice of a conversation
    still on screen takes focus immediately rather than waiting for a new view.
  - `testOwnerExitBeforeChosenShellAttachesKeepsTheShell` covers handoff,
    hiding, superseding navigation, shell exit first and an unrelated exit.
  - Native checks kept the same shell process and PTY, preserved search text
    and focused the shell on the first choice without a History return. Hiding
    the shell restored normal History return. Switching back to B just before
    or just after A’s exit focused B. All 206 Swift tests passed.
  - The independent source review confirmed the owner-exit fix and found no
    remaining blocker. Nonblocking follow-up: at compact width, if only the
    shell is shown and the user chooses its Freehand conversation just before
    Freehand exits, should the shell stay in front or should History open?
    The last displayed pane can keep the shell in front. Decide which should
    win and add a regression for that ordering.
- December 18, after Build 12: both Activity menus key each conversation
  by tab and run serial and check the serial before dispatching the action.
  The [same-ID regression](../Tests/FreehandWorkspaceTests/ActivityTests.swift)
  exercises a saved menu entry after another run starts, rejects that choice
  and accepts the fresh entry. All 218 Swift tests passed. Native menu tracking
  remains a manual check. This repair shipped in the
  [v0.4.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.4.0).

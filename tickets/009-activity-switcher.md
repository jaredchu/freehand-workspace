# FW-009 · Replace terminal tabs with an Activity switcher

**Status:** Implemented in current source (not v0.2.0), together with
[FW-008](008-resume-after-exit.md).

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

# FW-011 · Focus Mode

**Status:** Released in the [v0.3.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.3.0).
Full keyboard-only navigation and VoiceOver checks are pending.

With many saved conversations, live work is hard to find in the sidebar. Let
the user narrow it to what is running without losing the normal list.

## Interaction

- The filter button at the bottom right of the sidebar uses a neutral icon:
  outlined when off, filled when on, with no accent background. It has a
  tooltip and an accessibility label, value and hint. The shortcut and Workspace menu also work with
  the sidebar collapsed.
- The choice is remembered across launches in the app's own preferences
  (`FreehandWorkspace.FocusMode`), off by default. Nothing is written to
  Freehand's `config.json`.
- When on, list only otherwise visible projects with a LIVE, RUNNING or UNREAD
  conversation here, and only those rows, updating as sessions start, finish
  turns or exit. Leave out STOPPING…, saved History only, project shells and
  empty or pinned-only projects. List all matches in order, with no paging.
- Search intersects Focus Mode with its existing rules (project, title, ID,
  folder, new sessions before and after discovery, hidden aliases).
- An empty state explains the filter and offers **Show All Projects**
  (or **Search All Projects** to keep the search text). The
  footer count reflects the listed rows.

## Constraints

- Sidebar presentation only: the tab model, catalog, processes and the
  FW-008/FW-009 lifecycle are unchanged.
- Toggling, automatic row removal, search and nil List selection writes do not
  clear the shown detail, drafts, pinned History or an older History page.
- An unsaved rename survives its row leaving the focused list and a Focus Mode
  toggle. It is never saved implicitly.
  After Ctrl+D on the last conversation, its History with **Resume Here** stays
  until the user navigates.

## Implementation and verification

- [FocusMode.swift](../Sources/FreehandWorkspace/FocusMode.swift) holds the pure
  filter: `FocusMode.keeps` and `FocusMode.rows`, applied after
  `NewSessionRows.split`, so search and new-session membership are unchanged.
  Rows use the same status lookup they display (`tab(forSession:in:)`; a
  placeholder uses its own tab). With no terminals, no project is split.
- [LocalWorkspace.swift](../Sources/FreehandWorkspace/LocalWorkspace.swift)
  stores the preference with `@AppStorage`, builds the sections once per body,
  adds the footer toggle, the empty state and the footer count, and ignores nil
  List selection writes while Focus Mode is on. The detail pane still reads the
  unfiltered catalog.
- [Workspace.swift](../Sources/FreehandWorkspace/Workspace.swift): unpaged
  sections (`SectionPaging`) expand when Focus Mode turns on. The local sidebar's
  minimum width is 260 pt (demo unchanged at 230 pt) to keep Activity usable.
- December 17: [FocusModeTests](../Tests/FreehandWorkspaceTests/FocusModeTests.swift)
  add 6 deterministic tests of the pure filter on synthetic rows: kept statuses,
  order and more than five matches, top rows filtered by the status supplied for
  each, search intersection by title, ID and folder, unpaged sections, and the
  preference key and shortcut constants. They do not exercise views, the
  production status lookup or preference persistence (the native relaunch check
  below covers persistence). All tests passed; see the
  [project context](../docs/context.md#feature-backlog) for counts.
- Review fix (F1): the rename field moved out of the row to a bar directly above
  the sidebar List, outside its `.id(focusMode)`. It names the session it renames.
  `LocalWorkspace` holds the original saved snapshot and the draft. An edit token
  ignores callbacks from a replaced editor. Return saves a changed title, while
  Escape or moving focus cancels. Hiding the project removes the bar and cancels
  the edit. A native regression check reproduced draft loss before the repair.
  Afterwards, a right-click Rename draft survived ⇧⌘F both ways and a background
  exit removing its project; Escape canceled and Return changed only the original
  saved session. The sidebar ignores selection echoes when replacing the list:
  toggling both ways while viewing a running session’s History kept History open,
  including after the process exited.
- Native verification (December 17, isolated SwiftUI fixture with synthetic
  sessions): clicked the footer button with and without rows, then used
  ⇧⌘F and ⌘F with terminal
  focus. Seven live sessions in two projects showed without paging. Search
  narrowed the list; background exits removed a project without navigation.
  Ctrl+D on the last session left History and **Resume Here** reopened the same
  ID. Checked 760 pt and 940 pt windows, sidebar collapse and a fresh launch
  with the saved preference. No real sessions or installed build were used.
- Keep the shortcut in the Workspace menu, separate from the Search button.
  Switching list identity when paging changes avoids a reentrant AppKit table
  update observed in the native check. The 28 pt toggle sits 8 pt from the bottom
  and right edges of the sidebar, separate from the toolbar.

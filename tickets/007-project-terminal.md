# FW-007 · Project Terminal

**Status:** Implemented in source (unreleased) · [Backlog](README.md) · No release target

Run a command in the working session's folder without leaving Freehand. Open a
regular interactive shell on the right, not a second Freehand conversation or
a separate Terminal.app window.

![Proposed Project Terminal: a Freehand draft stays on the left while a shell runs a focused test in Harbor on the right](../docs/images/project-terminal-concept.png)

*Static concept using synthetic data. The commands and output are illustrative.*

## Open, use and hide

1. In an active embedded session, click **Terminal** in the header or choose
   **Workspace → Toggle Project Terminal** (**⌥⌘T**). First use opens
   the user's default interactive shell in the tab's launch folder. The button
   tooltip shows the full start path. No command is prefilled or sent.
2. Freehand stays on the left with its draft intact. The shell gets keyboard
   focus on the right. A blue top edge marks the focused pane. Click either
   pane to focus it. Keep one blue sidebar arrow on the Freehand conversation.
3. Start at 60% Freehand / 40% shell with a draggable divider. Keep at least
   420 and 320 points respectively. Below that combined width, use a compact
   **Freehand** and **Terminal** buttons in the detail area instead of an overlay.
   Resizing never starts or stops a process.
4. **×** or the shortcut hides the terminal and returns focus to Freehand.
   A small terminal symbol on the owning tab indicates a live shell even when
   hidden. Reopening attaches the same shell, preserving its commands, scrollback,
   draft and any directory changes. Label the header **Start:** rather than
   claiming the launch path is still the shell's current directory.

## Ownership and lifecycle

- **One optional shell per working tab.** Bind it to the live tab instance, not
  a project name, title, or inferred new-session ID. Two conversations in the
  same folder can have independent jobs. Switching tabs restores the destination
  tab's pane state. Never move a shell to a different project or send `cd`.
- **One right pane.** When [History is pinned](005-pin-history.md), show a
  **Terminal / History** switch. Opening Terminal temporarily replaces the
  reference, preserving the pin and reading position. Switching to History
  keeps the shell running. Hiding Terminal restores the prior pin if available.
  Showing a pin or switching tabs alone must never create a shell.
- **Independent input.** The focused pane alone receives typing, paste, Return,
  Ctrl+C and Ctrl+D. Freehand-specific Shift+Return and image-paste shortcuts
  never go to the shell. No AI tools or automatic run-from-answer actions.
- **Separate stop actions.** `exit` ends the shell. Retain its final output with
  **Restart** and **Dismiss**. **••• → End Terminal…** asks before terminating a
  live shell. Freehand's **Stop…** affects only Freehand. If Freehand exits first,
  keep the ended tab available until its shell is closed. Closing that tab or
  quitting must account for all live shells, including hidden ones. Canceling
  leaves both processes untouched. Never restore shell processes on relaunch.
- **Launch checks.** Use the exact validated working directory of the resumed
  session or new tab, including a worktree rather than its parent. Refuse missing,
  replaced or inaccessible folders with an inline error; never fall back to Home.
  Do not expose shell paths for hidden projects. No creation from read-only
  History, demo mode, or while a quit is pending.

## Implementation boundaries

Use a separate SwiftTerm view and PTY with a shell-specific owner. Keep it out
of Freehand's tab IDs, session discovery, folder reservations, turn polling,
unread counts and [reopen list](004-reopen-sessions.md). Reuse the right-pane
layout in [LocalWorkspace](../Sources/FreehandWorkspace/LocalWorkspace.swift)
and coordinate closing and quit with [the existing terminal controller](../Sources/FreehandWorkspace/EmbeddedTerminal.swift).
Pass executable and working directory separately, not via an interpolated
shell command. Keep the process alive independently of SwiftUI view lifetime.

## Acceptance checks for a prototype

- [x] Open twice in a disposable project with spaces in its path. Verify `pwd`,
  one shell process, no additional Freehand process and no automatic command.
- [x] Leave different drafts on each side. Switch focus, insert synthetic text and interrupt
  a foreground test command. Only the focused process receives the input.
- [x] Hide, resize, toggle pinned History, switch projects and return. Verify
  the original job, `cd`, scroll positions, selection arrow and unread state.
- [x] Try two tabs in the same folder and a newly discovered session. Verify
  no shell is shared, moved, or mistaken for a Freehand session.
- [x] Exercise missing or replaced folders, hidden projects, shell exit,
  Freehand exit, canceled close and confirmed quit. Check process cleanup and
  zero shell launches on startup.

## Implementation and verification

- [ProjectShell](../Sources/FreehandWorkspace/ProjectShell.swift) validates the
  original folder and account shell. [SessionTerminalDetail](../Sources/FreehandWorkspace/SessionTerminalDetail.swift)
  renders the split. See the [guide](../docs/guide.md#project-terminal) for controls.
- 170 Swift tests passed. [Lifecycle checks](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift)
  used real zsh processes with isolated homes; [new-session checks](../Tests/FreehandWorkspaceTests/NewSessionTests.swift)
  covered discovery without moving the shell or changing a reservation.
- A native 32-check run covered header activation, ⌥⌘T toggling, divider drag,
  two projects and a pinned third session, Ctrl+C, shell and Freehand drafts,
  refreshing, compact and wide layout, and both Cancel and End Terminal while a
  foreground command ran. A separate run opened the shell via the shortcut.
- Follow-up: an isolated native window sent real ⌘V key events with single-line
  and multiline text to each pane. Only the focused pane received text. The
  fixture supplied a private pasteboard directly to each view, using SwiftTerm’s
  bracketed text paste API rather than the general system clipboard. No command
  submission was needed. A mounted PTY regression also checks both destinations.
- **Before release:** manually repeat in the intended build with known harmless
  clipboard text. Verify both panes after a tab change and an unread jump. The
  private fixture does not claim to validate the general clipboard or Kitty path.

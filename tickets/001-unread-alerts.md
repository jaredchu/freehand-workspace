# FW-001 · Unread alerts

**Status:** Completed in source (unreleased) · [Backlog](README.md) · v0.2.0 target

When I switch to my editor, I want to notice finished turns without repeatedly
opening Workspace. Use the existing [UNREAD status](../docs/guide.md#sidebar-status),
not terminal output or a second activity detector.

## Acceptance criteria

- [x] The Dock badge counts unread tabs, not output events. Finish turns in two
  background tabs and verify the count goes from 2 to 1 to no badge as each is viewed.
- [x] ⇧⌘U focuses the oldest unread tab, even if sidebar search filters it out.
  With no unread tabs it leaves the current selection alone.
- [x] Local notifications are off by default. Ask for permission only on opt-in.
  Denial leaves the badge and shortcut usable.
- [x] Send at most one notification per transition to UNREAD. Say “Turn finished,”
  not “Succeeded.” Include at most project and title, never conversation text.
- [x] Output redraws, stopping, exiting and turns completed in the visible active
  tab produce no alert. Respect existing navigation restrictions during quit.

## Outcome and verification

[Unread alerts](../Sources/FreehandWorkspace/UnreadAlerts.swift) follow each
terminal's existing UNREAD status. See [controls](../docs/guide.md#unread-alerts).

- All 135 Swift tests passed, including [turn activity tests](../Tests/FreehandWorkspaceTests/TurnActivityTests.swift)
  for ordering, repeat samples, consent, delivery failure, stopping and exit.
- Native check: two disposable terminal tabs held and released synthetic session
  locks in reverse opening order. With both sidebar rows filtered out, ⇧⌘U
  focused each terminal in completion order. The Dock label changed from 2 to 1
  to none. A third press left selection alone.
- The menu test simulated denial, opt-in, two deliveries and opt-out. No system
  permission was requested. Actual banner presentation remains a manual check
  with an installed app and user consent.

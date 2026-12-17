# Feature backlog

The first seven features shipped in the [v0.2.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.2.0).

See the [project context](../docs/context.md) for existing constraints and
[guide](../docs/guide.md) for current behavior. Test changes with an isolated
`FREEHAND_HOME`, disposable projects and synthetic sessions. Record the outcome
and verification in each ticket before closing it.

## In progress

- [FW-010 · Terminal comfort and typography](010-terminal-comfort.md) — shared conversation
  font and interface styles implemented; cursor, bell, scrollback, pointer and zoom pending.

## Implemented in current source (not v0.2.0)

- [FW-008 · Resume in one click after exit](008-resume-after-exit.md) — return
  to the conversation automatically when Freehand exits.
- [FW-009 · Activity switcher](009-activity-switcher.md) — replace the tab strip
  with a shortcut to unread and running work.

## Released in v0.2.0

- [FW-006 · Session rename](006-session-rename.md) — edit the saved title inline.
- [FW-001 · Unread alerts](001-unread-alerts.md) — Dock count, jump shortcut
  and optional local notifications.
- [FW-002 · Find in conversation](002-find-in-conversation.md) — search across
  History pages and jump to highlighted matches.
- [FW-003 · Prompt outline](003-prompt-outline.md) — browse prompt previews
  or jump directly to a turn number.
- [FW-004 · Reopen previous sessions](004-reopen-sessions.md) — choose a
  previously resumed session after relaunch.
- [FW-005 · Pin history beside a terminal](005-pin-history.md) — keep one
  read-only page beside the active terminal.
- [FW-007 · Project Terminal](007-project-terminal.md) — optional interactive
  shell in the active tab's folder.

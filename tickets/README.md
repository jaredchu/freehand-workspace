# Feature backlog

The first seven features shipped in the [v0.2.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.2.0).

See the [project context](../docs/context.md) for existing constraints and
[guide](../docs/guide.md) for current behavior. Test changes with an isolated
`FREEHAND_HOME`, disposable projects and synthetic sessions. Record the outcome
and verification in each ticket before closing it.

## In current source

- [FW-022 · Native schedules](022-native-schedules.md) — Swift calendar,
  prompt-first CLI, local review, native draft dashboard and offline
  service rehearsal with recovery and sample run history. A separate
  [Preview helper check](022-native-schedules.md#preview-helper-check) runs only sleep.
  [Execution authorization](022-native-schedules.md#execution-authorization-rehearsal)
  is an offline rehearsal. [Local signing](022-native-schedules.md#local-signing-experiment)
  worked with disposable XPC fixtures. [Local-only upgrade tests](022-native-schedules.md#local-identity-and-upgrades)
  found no silent ad hoc draft handoff. A self-signed same-signer upgrade failed
  a [login Keychain read](022-native-schedules.md#login-keychain-upgrade-check)
  without interaction. A [Developer ID Application trial](022-native-schedules.md#developer-id-signing-trial)
  passed static checks for both roles. [Signed test builds](022-native-schedules.md#developer-id-peer-and-upgrade-trial)
  exchanged XPC challenges and reopened a same-signer fixture, not an ad hoc
  draft. [Service coordination](022-native-schedules.md#service-coordination)
  handles one synthetic wake at a time and verifies the recorded result
  after observer exit. A [helper key rehearsal](022-native-schedules.md#execution-key-rehearsal)
  reopened a fixture after process restart with a temporary file Keychain only.
  The service rehearsal does not enroll a service. On a separate path, staged
  Preview can [enable individual scripts](022-native-schedules.md#workspace-controls)
  after explicit review and confirmation.
- [FW-021 · Ask Freehand](021-ask-freehand.md) — review a pinned sample
  before asking about a scheduled attempt or a short schedule history.
- [FW-020 · Preview package](020-engine-package.md) — offline engine checks do not
  register timers. The packaged script runner is a separate live capability.
- [FW-019 · Runner health](019-runner-health.md) — distinguish the scheduled
  parent process from an open ledger row in Watch.
- [FW-018 · Engine events](018-engine-events.md) — headless Python source and
  optional scheduled script and ACP milestones in Watch.
- [FW-017 · Watch scheduled attempts](017-watch-schedules.md) — optionally sample
  local schedule history while the sheet is open.
- [FW-016 · Local Schedules](016-schedules-view.md) — inspect registered timers
  on demand while idle. No job controls.
- [FW-015 · Schedule snapshot](015-schedule-snapshot.md) — manual metadata
  projection and Swift reader for FW-016.

- [FW-014 · Schedules](014-schedules-demo.md) — inspect fictional jobs and
  follow a simulated run without connecting a scheduler.

## Released in v0.4.0

- [FW-013 · Scheduler session status](013-scheduler-status.md) — show
  the recorded outcome of scheduled Freehand Scheduler runs on saved sessions.
- [FW-009 · Activity switcher](009-activity-switcher.md) — reject menu items
  for ended runs even after a same-ID relaunch.

## Released in v0.3.0

- [FW-010 · Terminal comfort and typography](010-terminal-comfort.md) — shared
  text size, steady cursor, silent bell and longer Project Terminal scrollback.
- [FW-011 · Focus Mode](011-focus-mode.md) — list only live, running and unread
  conversations in the sidebar (⇧⌘F).
- [FW-008 · Resume in one click after exit](008-resume-after-exit.md) — normally
  return to available History after a foreground exit; an active [project shell](../docs/guide.md#project-terminal) can stay in front.
- [FW-009 · Activity switcher](009-activity-switcher.md) — replace the tab strip
  with a shortcut to unread and running work.

## Closed without shipping

- [FW-012 · Jump to latest](012-jump-to-latest.md) — removed the prototype;
  use Freehand’s built-in newer-lines hint, Page Down and End.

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

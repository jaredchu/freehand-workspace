# FW-013 · Scheduler session status

**Status:** Released in the [v0.4.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.4.0).

Freehand Scheduler starts Freehand sessions on a schedule. Those sessions are
listed with every other saved conversation, but nothing showed which ones a
scheduled run created, or how that run ended.

## Interaction

- A saved session row shows one symbol for the last scheduled run the
  Scheduler recorded for that exact session ID: Running
  (`calendar.badge.clock`), Completed (`checkmark.seal`), Failed
  (`xmark.octagon`) or Interrupted (`stop.circle`). The short age stays beside
  it.
- The tooltip and the spoken row label add the outcome, job ID, start time and,
  when recorded, finish time and duration.
- A live Workspace terminal for the session wins: its LIVE, RUNNING, UNREAD,
  or STOPPING… badge is shown instead.
- Badges come from the Scheduler's own records, so ended runs keep their badge
  after the app is relaunched. A run started or ended outside the app updates
  the sidebar without a manual Refresh.
- **Completed** means the Scheduler recorded success. The run's results are not
  checked. **Running** is the last recorded state, not a check that a process is
  still alive.

## Data and limits

[SchedulerStatus.swift](../Sources/FreehandWorkspace/SchedulerStatus.swift)
reads generated `io.freehand-scheduler.*.plist` LaunchAgents in the user's
Library. It checks the label, `launchd-tick` arguments and `FREEHAND_HOME`,
including symlinked home folders. It reads the associated config to check
for a custom state location. It skips configs containing `state_directory`
or Unicode escapes outside comment lines. This conservative text check is
not a TOML parser. It does not launch anything or control jobs.

Only the default `.freehand-scheduler/runs.sqlite3` next to that config is
supported. The reader refuses symlinked file leaves and state folders, uses
SQLite read-only, skips WAL and never selects reports or errors. Limits:
32 matching agent names, 64 KiB per plist, 256 KiB per config, 256 MiB per
ledger, 4,096 rows with session IDs per ledger and a SQLite step budget.
A failed query or row overflow suppresses the snapshot rather than using
partial results. Manual runs, ambiguous IDs across the records read, unknown
states and malformed records have no badge.

[LocalWorkspace.swift](../Sources/FreehandWorkspace/LocalWorkspace.swift)
polls off the main thread every ten seconds while open. An unlisted session
folder triggers up to three catalog retries per uninterrupted appearance.
A missed ledger read can reset the counter; these retries never start jobs.
A transition from running to finished requests a refresh without reloading
open History. Badges do not
change Activity, Focus Mode, unread state, project counts or resume behavior.

## Verification

Run `swift test --filter SchedulerStatusTests` using an isolated `FREEHAND_HOME`.
The [tests](../Tests/FreehandWorkspaceTests/SchedulerStatusTests.swift) create
temporary agents, configs and ledgers. They cover outcomes, timing, deleted
records, excluded jobs, profile matching, symlinks, WAL sidecars, oversized
histories, reload coalescing and bounded retries. See the
[project context](../docs/context.md) for final verification and release status.

### Scheduler 0.5.0 compatibility

December 18: the installed Scheduler 0.5.0 generated a disposable LaunchAgent
plist without registration. Two due checks with a fictional document and
Freehand 0.1.5 against a loopback provider produced one scheduled run. Compiling
`SchedulerStatus.swift` with FreehandCore and reading these files found the
exact session on disk, its job ID and Completed outcome. An unrelated profile
had no badge. Plist, config and ledger SHA-256 values were unchanged. This checks
record compatibility, not live menu behavior or LaunchAgent dispatch.

# FW-017 · Watch scheduled attempts

**Current source, not the installed app or v0.6.0.** In local Workspace open
**Schedules → Watch** to follow this account's registered timers, across
projects and profiles. Opening the sheet alone still reads nothing. Keep the
[trusted local installation and packaging requirements](016-schedules-view.md#operational-boundary).
**Read schedules** and **Refresh** remain [one-shot idle checks](016-schedules-view.md).
Neither mode starts a job, changes registration, invokes AI or verifies delivery.

[FW-018](018-engine-events.md) adds optional timestamped milestones from the
Workspace engine variant. [FW-019](019-runner-health.md) adds **Running**
for sampled runners. An open record without a verified process sample shows
**Unknown**. Original 0.5.2 has no runner identity.

## What you see

- Watch reads immediately, then waits five seconds **after** each capture. No
  overlapping reads within a sheet. **Stop watching** clears the list, not the
  jobs. Closing the sheet cancels the task. Failed capture stops observation
  and hides results; choose Watch again to reconnect. A sample older than 15
  seconds is hidden while waiting for fresh evidence. The idle view keeps 60s.
- **Open records** means a scheduled attempt with a start but no recorded
  finish. This includes stale records and is **not** a running-process count.
  Select a script or AI job to follow the latest scheduled attempt. An AI
  session marker appears only when a session reference was recorded. No
  session creation time, tool stream or percentage is inferred. On completion
  the selected job can remain outside the filter. A newer attempt replaces
  the previous timeline for that ID. The header time is the sample start,
  not the time of any particular event. A start or finish after this cutoff
  but before the ledger read makes history unknown until a later sample.
  A change in launchd process activity alone does not invalidate registration.
- Sampling may skip short runs and intermediate changes. Manual runs are
  excluded. A changing/unavailable ledger is unknown, not healthy or missed.
  Local timers show receipt metadata only. No backfill or persistent event log.

## Reader boundary

The [bridge](../Tools/ScheduleCapture.swift) invokes the same pinned reader
with a fixed `--watch-sample` flag. No paths, arguments or commands from the UI.
Watch only inspects history for verified configurations with an unambiguous
paused or enabled registration; it rechecks the timer and registry. These
checks do not give an atomic view across jobs or prevent changes after sampling.

For scripts and scheduler jobs, the [exporter](../Tools/schedule_snapshot.py)
reads a bounded copy of each ledger into the trusted short-lived Python process.
The image can include sensitive report and error bytes. SQLite queries that
copy in memory; the app gets only bounded metadata, including a session-present
flag, never report contents or session IDs. No SQLite connection to a live file,
runner lock, persisted snapshot or raw log. This trades memory and repeated
local reads for avoiding contention with the writer. Use trusted local files
only. Watch needs Python SQLite `deserialize`, rollback format, no journal,
WAL or SHM sidecars, a stable file fingerprint and at most 16 MiB per ledger.
Ineligible history stays unknown. A busy database can recover on a later sample.

## Verification and next step

Run the [offline suites](016-schedules-view.md#verify-offline). Include an
exclusive writer, uncommitted update, interrupted record, session marker,
filter exit and stale data. With a fictional sheet capture, check no initial
request, serial samples, error, reconnect and stop. Do not activate a job to
test monitoring. See FW-018 and FW-019 for the subsequent event and
process checks. Neither proves missed slots or real-time tool progress. Keep permissions,
installation and migration separate.

**December 30 · development checks.** An offscreen AppKit host injected
fictional captures into the sheet. Opening made zero requests; Watch followed
start, session marker and failure on successive samples. The Open records
count fell from one to zero without losing the selection. Stop cleared the
list with no fourth request over the next 5.6 seconds. Stop during a delayed
read cancelled the request. A simulated timeout hid the list and a new Watch
reconnected. These are manual harness checks, not automated UI regression
coverage or an installed-app test. Separately a synthetic writer completed
200 exclusive transactions with zero SQLite busy timeout while a second
process sampled; changing evidence returned unknown. This does not establish
production performance or an absence of contention in all environments.

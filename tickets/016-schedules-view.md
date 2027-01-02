# FW-016 · Read-only Schedules in local Workspace

> Historical record. The registered inventory and its reader have been
> retired. The UI and checks below describe the former integration, not
> current instructions. See [native monitoring](../docs/daily-script-scheduler.md#monitor-scripts).

**Manual mode in current source.** This ticket describes Read schedules and
Refresh only. For opt-in updates see [Watch](017-watch-schedules.md). The
account-wide inventory is separate from saved-session badges.
[The demo](014-schedules-demo.md) remains fictional.

## Use

In local mode, choose the **Schedules** tab beside **Projects**. Opening it
does not request an inventory. Choose **Read schedules** only while jobs are
idle and you trust this Mac account's Scheduler installation, registry and
local files. The registry can include other Freehand profiles and projects,
including projects not visible in the sidebar. **Refresh** makes one more
request. No scheduled job or AI session is started.

The sidebar shows jobs; the right pane starts on [Overview](017-watch-schedules.md#overview-and-background-watch)
when unfiltered. Select a job to see status, timing and
**Ask Freehand**. Use ⌘F to narrow job IDs without changing the Projects
search. Filter totals count the whole sample, not just search results. Return
to **Projects** to clear the sample unless you explicitly chose **Watch in
Projects**. This does not stop any
terminal or job. Activity navigation returns to Projects too. History stays
mounted but inactive, so the current page and Find survive a tab round trip.
Returning to a running terminal restores that run, not a replacement session.
Opening sidebar search is explicit; restoring a tab must not steal focus.

- **All**, **Needs attention**, **Paused** and **Enabled** count matching IDs.
  They overlap. A paused timer with drift is in two filters. Attention includes
  conflicting or unknown timer state, drift, unavailable verification, missing
  paused history, claims without reports, failures, interruptions and uncertain
  activity. No record alone does not establish a missed run.
- A selected ID can stay visible outside its filter after a refresh; it is not
  counted as a match. Disappearing jobs are not retained. Unsupported or failed
  reads and expired snapshots replace the list, not a healthy zero count.
- The header uses Mac local time. Job times use the named schedule zone.
  **Next nominal** is a calendar time, not an activation promise. Compare
  **Last nominal** with the latest scheduled attempt's **Slot**. A receipt
  is not verified delivery; a running record is not proof of liveness.
- No automatic refresh. A one-second display timeline checks the capture's
  60-second freshness window without calling Scheduler. Use Refresh if needed.

## Diagnostics

In current source, Read and Watch put a short explanation in **Needs
attention**. Select the job for guidance on the latest failed scheduled
attempt. Unrecognized failures say **Cause unknown**. A script exit status
has no universal meaning. Compare it with the script's own checks.

**Dependency health** is separate and describes this sample, not conditions
at failure time. Verification covers the registered LaunchAgent, plus the
configuration for scripts and scheduler jobs and the pinned script for scripts.
It does not inspect a script's internal pins, skills, prompts or external inputs.
A matching registration can coexist with a failed run. Drift withholds history;
review changes before considering a new pin. No repair or retry is automatic.

[Ask Freehand](021-ask-freehand.md) includes the bounded failure category or
exit status in **This run** and current registration checks in **Schedule**.
Both diagnostics state which inputs were not inspected. On drift the detail view
and **Schedule** both warn that only the first failed check is reported,
later registration checks may not have run and history is withheld.
Check the review before sending. No raw errors are included.
See [failure metadata](015-schedule-snapshot.md#failure-metadata).

## Operational boundary

Except in [packaged Workspace and Preview](020-engine-package.md#local-workspace),
the [capture helper](../Tools/ScheduleCapture.swift) needs the default uv tool
installation at `~/.local/share/uv/tools/freehand-scheduler/bin/python3` and
Scheduler **0.5.2**. No PATH or shell fallback. The installed Python and its
packages are trusted user-level code, not a sandbox. SwiftPM copies the
exporter into `FreehandWorkspace_ScheduleBridge.bundle`.
Keep the bundle beside the built executable or in the app's Resources folder.
Both flat and `Contents/Resources` layouts are supported. The version check
is for the installed Scheduler, not the Swift toolchain. Missing or changed
reader bytes fail closed. Review any script change before
updating its SHA-256 in `ScheduleCapture.swift`.

The uv path passes the verified code via `-IB -c` with no job arguments.
Packaged apps use `-ISB -c` with their own Scheduler resource path. The
child has a minimal environment, no terminal, discarded stderr, a 128 KiB
stdout cap and a 12-second execution budget. Cancellation, timeout and overflow
stop the private process group. Only complete successful output is decoded.
This is not a hard real-time guarantee for stalled system calls. No snapshot
files, raw command text, prompts, logs or reports are shown or saved by the view.

Only verified registrations observed disabled and unloaded qualify for a history
read. The adapter checks the timer again and discards the history if it changed
or became unavailable. This is not an atomic snapshot. The [v1 restrictions](015-schedule-snapshot.md)
still apply. No runner locks, controls, polling of active ledgers or real project
mapping. A concurrent manual writer is not excluded by launchd state.
Watch uses a separate memory-image path, not this idle reader.

## Verify offline

Run the [Python suite](015-schedule-snapshot.md#offline-checks) and `swift test`
with an isolated `FREEHAND_HOME`. To include the optional end-to-end synthetic
transfer test, use Python 3.11+ from the checkout root:

```sh
SCHEDULE_TEST_FIXTURE="$(cd Tools && python3 -B test_schedule_snapshot.py)" swift test --filter ScheduleInventoryTests
```

This [test suite](../Tests/FreehandWorkspaceTests/ScheduleInventoryTests.swift)
uses synthetic rows and disposable process checks. Verify first-read, refresh,
failure and expiry in the inventory
with an injected capture before any operator-authorized local comparison.

December 30 source checks (Swift 6.4.4): the isolated suite passed 265 Swift
and 11 Python tests, including the transfer fixture. An offscreen AppKit host
observed zero requests on opening, one after Read schedules, and no automatic
second request on expiry. Simulated refresh failure replaced the inventory.
The default build put the exporter in `Contents/Resources`; the deprecated
native backend put it at the bundle root, which the initial nested-only lookup
missed. Both products passed the revised resource check. Keep both layouts
until clean builds on all supported toolchains no longer need the flat one.
This did not test Swift 6.2, an installed app or a live job.

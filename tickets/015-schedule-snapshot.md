# FW-015 · Read-only schedule snapshot

> Historical record. The registered inventory and its reader have been
> retired. The UI and checks below describe the former integration, not
> current instructions. See [native monitoring](../docs/daily-script-scheduler.md#monitor-scripts).

**Source prototype, now used by [FW-016](016-schedules-view.md), not a release.** Keep [the demo](014-schedules-demo.md)
fictional. This is a manual bridge from a trusted, installed Freehand Scheduler
0.5.2 to FreehandCore, not a
new agent, polling service or control path. The existing session badges do not
use this contract. No project assignment, raw diagnostics, session links, live
progress, delivery verification or execution controls in v1.

## Capture boundary

Only an authorized operator should run the exporter.
Use the trusted Python 3.11+ interpreter in the exact Scheduler environment,
with `-IB` and the script as its only input. The script takes no arguments.
It checks the installed distribution version, uses its private `local_script`
API, reads the login user's registry and verifies enrolled files. It asks
launchd about the registered labels (including aliases) independently of
configuration drift. Draft entries have no probe or history. Do not run jobs
or grant permissions for diagnostics. Treat stdout as private: IDs, schedules,
times and outcomes are sensitive. Do not persist snapshots in the checkout.

`verify` checks registered plists and configuration, including script pins;
it does not execute jobs. A mismatch does not authorize reading changed
history. For verified scheduled scripts and agents, the adapter reads slot,
start, finish and status for up to four **scheduled** attempts, ignoring
manual triggers. Only the latest attempt qualifies for classification below,
and only if it failed. Read uses a read-only immutable SQLite connection for an
apparently idle, user-owned ledger up to 256 MiB, rejecting linked leaves,
sidecars and observed file changes. A local timer uses only the engine's
claim/report metadata check for its nominal slot. Missing or unreadable
history does not mean the job has never run. The projection makes no retry.

Use only with trusted local files and a quiescent scheduler. The file checks
are conservative observations, not a lock, hostile path defense or atomic
snapshot. Re-reading the registry detects a different parsed inventory at
completion, not transient changes. Observations may straddle a transition.
Do not poll active ledgers. FW-016 adds a bounded manual runner and freshness
checks. The adapter skips history unless the timer is disabled and unloaded,
and discards history on a changed second probe. This does not exclude a
concurrent manual writer.

## Contract

Consume only complete stdout on exit zero. `ScheduleSnapshot.read(_:now:)`
accepts at most 128 KiB, schema 1 and 64 unique jobs. Times are UTC Unix
seconds; local `at` is HH:mm and `weekdays` uses Monday = 0. The capture start
must be within the preceding 60 seconds at decode. Missing, stale, incompatible
or invalid payloads are errors, not zero jobs. Unknown extra fields are ignored;
unknown enum values invalidate the snapshot. A valid empty registry is distinct
from partial observations on individual jobs.

- `configuration` and `timer` are separate. Disabled **and** unloaded means
  paused, even when configuration drift is present. A loaded timer is not a
  live job. A recorded `running` attempt is uncertain, not confirmed progress.
- `nominal` and `nextNominal` are calendar slots, not proof of eligibility.
  `latest` can refer to another slot. `nominalResult` only matches a recorded
  attempt at that exact slot. No inference of a missed run from absence.
- `published` and `held` describe local receipt metadata only. Success does
  not verify delivery. Do not infer failure stage from missing session data.

## Failure metadata

For Read and Watch, registration verification can identify a `mismatch` of
`plist`, `config` or `script` on drift. Only exact verifier messages qualify.
This reports the first failed check, not an exhaustive list. No history is
read on drift. The exporter opens no new dependency files.

For the latest failed scheduled attempt only, the short-lived reader queries
`error` by job, slot, trigger, start, finish and status. It classifies at most
1,024 bytes of text locally. Only a script `exitCode` (1–255) or a known
`reason` enum can leave the reader. Negative signal returns, missing columns,
unfamiliar errors and ambiguous matches leave the outcome intact without a reason.
Never copy paths, identifiers from the error, raw messages or reports into the payload.
A category summarizes what was recorded, not independent proof of cause.
See [the UI](016-schedules-view.md#diagnostics) and the
decoder.

## Offline checks

Run `python3 -IB -m unittest discover -s Tools -p 'test_schedule_snapshot.py'`
and `swift test --filter ScheduleSnapshotTests`. The Python tests
use synthetic SQLite files, a fake inventory and validation functions from
this checkout’s Scheduler. They do not run jobs. The generic `Invalid input:`
pattern uses synthetic text, not a verified engine-specific error producer.
Swift tests
exercise the decoding and evidence rules. Neither test suite needs a registered timer.

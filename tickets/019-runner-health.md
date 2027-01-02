# FW-019 · Scheduled runner health in Watch

> Historical record. The registered inventory and its reader have been
> retired. The UI and checks below describe the former integration, not
> current instructions. See [native monitoring](../docs/daily-script-scheduler.md#monitor-scripts).

**Source only.** Use **Schedules → Watch → Running** to find scheduled
attempts with a sampled Python parent. **Open records** also includes attempts
without a finish for which activity is unknown, suspended or apparently lost.
Timer registration and execution are separate: pausing a timer need not stop
an earlier attempt. Selecting a row keeps it visible across filter changes.

| Watch label | Evidence at the last check |
| --- | --- |
| Running | Original runner runnable or sleeping, including ordinary waits. Not proof that Bash, a tool or the AI provider is making progress. |
| Unresponsive | macOS reported the runner stopped (including debugging). It can resume. A silent script, slow provider or sleeping deadlock cannot be diagnosed from this signal. |
| Interrupted* | Original runner missing, zombie or PID reused by an inspectable process with the same effective user. The attempt is still open. A child might survive; do not infer a safe retry. |
| Unknown | No usable runner evidence for an open attempt. Older engines, unavailable probes and incomplete events can all cause this. So can a PID now belonging to another user. |
| Interrupted, Failed, Succeeded | Authoritative recorded outcome. Not independent proof of output delivery. |

The star is a sample, not a write. Only the engine closes a stale open attempt
on its next eligible pass under its existing lock. The viewer never signals,
retries or takes that lock. Watch waits five seconds between reads, hides
samples older than 15 seconds and can miss short runs. No heartbeat or timeout
inference. The [existing reader limits](017-watch-schedules.md#reader-boundary)
apply, including trusted local state only.

## Evidence and limits

Only `0.5.2+workspace.2` supplies the macOS probe. The first optional scheduled
[event](018-engine-events.md) transaction stores local owner metadata in
`run_owners` in the existing ledger. It matches job, exact slot, trigger, exact
start, device and inode. Only the sole open attempt in that stable image with
a valid event prefix is eligible. The [probe](../Scheduler/freehand_scheduler/health.py)
uses Darwin `proc_pidinfo` with the recorded PID, verifies effective user and
process birth time and emits only a coarse enum. Owner metadata stays in the
private ledger; it is not a portable identity or protection against a forged
ledger. No manual attempts or local timer receipts acquire live status.

Workspace still accepts trusted uv Scheduler `0.5.2` and `0.5.2+workspace.1`
without the new probe. Building the app does not install a different engine.
No existing job was enabled, changed or migrated.

## Checks and next gate

Run the [offline engine tests](../Scheduler/README.md),
`python3 -IB -m unittest discover -s Tools` and `swift test` in disposable profiles. The macOS tests stop, resume
and kill a disposable child to verify sampling, and separately kill a disposable
runner **after** its Bash child exits but before the finish record to verify
reconciliation without replay. The fake ACP regression verifies that only the
scheduled attempt gets an owner, not a manual attempt in the same ledger. Separate isolated checks
used Bash and a fake ACP endpoint with Workspace closed. Watch projection saw
suspension, resumption, normal completion and a missing parent before locked
reconciliation; a repeated tick did not redispatch the crashed slot. Replayed
fixture rows in SwiftUI, not a live provider or installed-app test.

[Headless packaging and rollback](020-engine-package.md) were exercised in isolation. Confirm a single
timer owner before any separately authorized cutover. A process check alone
cannot tell whether work inside a live runner is stalled.

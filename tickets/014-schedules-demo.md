# FW-014 · Schedules in the sample workspace

**Implemented in source for `--demo` only.** Not part of v0.6.0. This is a
simulation in memory, not the installed timer inventory. The existing
[scheduled session badges](013-scheduler-status.md) in local mode are unchanged.

## Try it

[Run the demo](../README.md#try-the-demo). With an empty search, choose
**Schedules** above the projects (ten jobs) or under Harbor or Orchard (four
jobs each). The two unassigned jobs appear only in the global list.
Choosing a different scope opens a fresh clock at 09:00:03 ICT on May 12.

- Select **Running** and keep **Mirror assets** selected. **Play demo** moves
  both running fixtures forward. You can also advance one second at a time.
  The script reports four copies, then eight, then fails. Its row stays
  selected outside the filter but stops contributing to the running count.
  Switch to another filter to leave the retained row.
- Reset the clock and inspect **Morning brief**. A sample session, reader
  and reply appear. A saved response is not verified delivery. Expand the
  example question below the timeline; **Run** and **Schedule** change its
  scope. These are fixed examples. Nothing is sent to an AI provider.
- **Needs attention** and **Paused** overlap. **Gallery archive** is paused
  with a registration mismatch. **Rebuild index** failed before session
  creation. **Endpoint check** missed a slot after a successful day. **Scan
  references** has a running record without fresh activity: uncertain, not live.
- Use the **Sample data** menu to simulate an absent or incompatible CLI or
  stale data. Counts and activity are unknown until the sample is restored.

## Timer controls

- Select **Rebuild index** → **Pause timer…**. Check the name, current
  and proposed state and first suppressed slot. **Cancel** changes nothing.
  **Confirm Pause** adds the timer to **Paused** but keeps the failed
  attempt and **Needs attention**. Resume from **Paused**: the row stays
  selected outside the filter. Nothing runs or changes the past.
- **Snapshot report** can resume. Check **Simulate incomplete change**
  before confirming to model an enabled but unloaded timer. A partial pause
  leaves a disabled but loaded timer. Both need attention, neither counts as
  paused. The view checks the resulting sample flags, reports no success
  on a mismatch and never retries. **Reset demo** restores the original clock
  and all timers. Changing project scope also starts a fresh simulation.
- **Draft digest** is inside the catch-up window. For these daily ICT samples,
  block both actions from two minutes before the slot through two minutes
  after its ten-minute grace period, inclusive, matching the buffer in
  [the engine](../Scheduler/freehand_scheduler/local_script.py). Real loading
  can start work even outside that window. This is not a dispatch guarantee.
- Drift, busy or uncertain runners and incomplete transitions block review.
  Changing selection, filter or source cancels it. Reviews expire after 60
  real seconds, even with playback paused. Confirmation rechecks the selected
  timer and eligibility. No command is issued to any backend.

## Boundary and checks

[The model](../Sources/FreehandWorkspace/ScheduleDemo.swift) builds synthetic
rows directly, not a decoder for any scheduler format. Labels, stages,
progress, timer state and delivery evidence are fictional observations.
[The view](../Sources/FreehandWorkspace/ScheduleDemoView.swift) advances the
clock in memory. No connection to a scheduler, session or notification service.

Run `swift test --filter ScheduleDemoTests` with an isolated `FREEHAND_HOME`.
[Tests](../Tests/FreehandWorkspaceTests/ScheduleDemoTests.swift) cover scopes,
counts, spoken summaries, evidence differences, selection, source loss, expired
or replayed confirmations, window boundaries and partial changes.
See [project context](../docs/context.md#feature-backlog) for native checks.
[Local Schedules](016-schedules-view.md) still has no timer controls.

## Offline engine check

December 31: the [Swift test driver](../Tests/FreehandWorkspaceTests/ScheduleControlTests.swift)
opens a [test-only exchange](../Scheduler/tests/control_fixture.py) for Catalog
export or Snapshot report. It waits for Python to prepare the review before
consuming the same Swift confirmation as the demo. Cancel closes the pipe.
Only matching confirmations reach the real `disable` or `enable` functions.
The child uses a temporary private registry, pinned files, fake time and
simulated launchd. Subprocess creation in the fixture is blocked. Neither
app mode runs the driver. No new CLI command, persistent control service or
change to the existing CLI recovery policy.

The [engine](../Scheduler/freehand_scheduler/local_script.py) binds a single-use
confirmation to the effective registration, service target, plist, action and
next slot. It checks again at confirmation and before each mutation, including
both clocks (60 seconds), the buffered window and the expected intermediate
state. A loaded service must have matching identity, path, zero active count,
no PID and explicit idle state before pause. Resume requires a disabled override
and service not found. These observations are about the registered service,
not proof that no detached or manually launched process exists. Absence of
history is not idle evidence.

[Engine tests](../Scheduler/tests/test_controls.py) cover a new busy signal,
changed pins, contradictory or unavailable probes, expiry, window entry,
interrupted resume and a successful return contradicted by fresh readback.
`refused` means no mutation was sent; `partial` means observed mixed flags;
`unverified` means the requested transition could not be confirmed. Never
retry automatically. The interrupted fixture required a separate explicit
disable to restore the disabled, unloaded state. `verified` requires both
steps, engine success and a separate observation of the expected state.

Run `swift test --filter ScheduleControlTests` with an isolated `FREEHAND_HOME`
and Homebrew Python 3.14, plus the [engine tests](../Scheduler/README.md).
The checks are not atomic. Four additional offline regressions cover an
interrupt escaping after enable, failure to unload, loss of service readback
and an error return despite an observed override change. An escaped exception
or missing final reply is unverified, not evidence of cancellation. Do not
retry. An individual command error does not itself decide the outcome: the
engine can continue when independent probes confirm the expected transition.

## Single agent check

December 31, macOS 27.3.1, arm64. One separately authorized disposable
LaunchAgent ran only `/usr/bin/true`, with RunAtLoad and a 60-second interval.
The private harness used a scratch registry, the source engine and the login
GUI domain. It restricted mutations to this label and plist. No app UI,
installed registry, real job, model or production timer was part of this test.

- A linted plist on an external APFS volume with ownership disabled failed
  bootstrap (status 5). The system log reported bad ownership or permissions
  (122). No service or override appeared. This does not isolate the exact
  filesystem check. With separate permission, only the plist was restaged in
  a private temporary directory on ownership-enabled internal APFS under the
  same label. The harness pointed the engine's agents directory there; no
  volume permissions or production path defaults changed. Do not turn that
  exception into a fallback. Recheck the intended installation path separately.
- After loading, the host reported the expected service, path and executable,
  one run, exit 0, idle state, zero active count and no PID. Reviewed pause
  returned `verified` (disabled, unloaded). On resume, the harness deliberately
  raised `InterruptedError` after real enable but before dispatching bootstrap.
  The engine returned `partial` (enabled, unloaded). Explicit disable restored
  disabled and unloaded. A new reviewed resume returned `verified` (enabled,
  loaded). The reloaded service again reported one run, exit 0 and idle state.
- Cleanup booted out the service and removed the plist, its private system
  temporary directory and the test registry. A subsequent probe found no
  service. The unique test label still had an explicit `enabled` override;
  this does not load a service. Other override values matched the preflight
  snapshot. Do not reuse the label or reset the domain to remove the entry.

This checks one engine path, not repeated interval firing, reboot persistence,
process death, atomicity, the installed app or a handoff of existing jobs.
Keep local timer controls read-only. Any further host experiment or real
transition needs separate authorization.

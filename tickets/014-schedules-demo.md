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
[Local Schedules](016-schedules-view.md) still has no timer controls. Before
real activation, exercise the engine with a disposable process manager and
verify fresh identity, state and failure handling without calling launchd.

# FW-014 · Schedules in the sample workspace

**Implemented in source for `--demo` only.** Not part of v0.6.0. This is a
read-only UI rehearsal, not the installed timer inventory. The existing
[scheduled session badges](013-scheduler-status.md) in local mode are unchanged.

## Try it

[Run the demo](../README.md#try-the-demo). With an empty search, choose
**Schedules** above the projects (nine jobs) or under Harbor or Orchard (four
jobs each). The unassigned local timer belongs only to the global list.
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

## Boundary and checks

[The model](../Sources/FreehandWorkspace/ScheduleDemo.swift) builds synthetic
rows directly, not a decoder for any scheduler format. Labels, stages,
progress, timer state and delivery evidence are fictional observations.
[The view](../Sources/FreehandWorkspace/ScheduleDemoView.swift) advances the
clock in memory. It has no scheduler, session, notification or write controls.

Run `swift test --filter ScheduleDemoTests` with an isolated `FREEHAND_HOME`.
[Tests](../Tests/FreehandWorkspaceTests/ScheduleDemoTests.swift) cover scopes,
counts, spoken summaries, evidence differences, selection and source loss.
See [project context](../docs/context.md#feature-backlog) for native checks.
Before any live integration, test a separate read-only snapshot adapter with
partial and unknown data, label aliases and no run or mutation capability.

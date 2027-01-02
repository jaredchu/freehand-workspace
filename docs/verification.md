# Workspace verification notes

Historical evidence, not a test plan or authorization to repeat a host check.
For current work see [project context](context.md). Public archive checks are
in the [release record](first-release.md) and [v0.6.0 notes](release-0.6.0.md).
[FW-022](../tickets/022-native-schedules.md#disabled-catalog-readiness) records
the limits of offline schedule checks.

## Packaging checks

December 2026 checks used signed builds, isolated demo launches and test
restores of previous bundles. Installer checks covered changed-bundle and
relaunch refusals, retention after a simulated restart, and rollback. See the
[packaged reader procedure and rehearsal caveat](../tickets/020-engine-package.md#local-workspace).
The December 31 checks included signature and receipt verification, a read-only
inventory comparison, fixture Read and Watch checks and 371 passing Swift
tests. None established live scheduling or delivery.

Two regressions matter when repeating these checks: a stale retry for a
trashed session ID was reproduced before the fix, and a split-width Activity
test once observed a stopping shell. Waiting for controller completion passed
ten focused repeats without an application change.

## Native checks

- **Focus Mode, Dec 17:** 192 Swift tests passed (146 Workspace, 46 Core),
  including six [filter tests](../Tests/FreehandWorkspaceTests/FocusModeTests.swift).
  [FW-011](../tickets/011-focus-mode.md#implementation-and-verification) used
  seven synthetic sessions. Native checks covered footer, keyboard shortcuts,
  search, Ctrl+D and resume, collapsed sidebar, preference persistence, and
  retaining a rename draft and History across filter changes.
- **Session navigation, Dec 17–18:** Two rapid launches in one folder produced
  distinct mappings without reproducing an earlier `NSTableView` warning.
  That does not rule out an intermittent problem. A native compact-pane test
  reproduced the outgoing view reclaiming a terminal during teardown. Ignoring
  repeat updates for the same view passed ten handoffs. See [Activity](../tickets/009-activity-switcher.md)
  for the subsequent stopping-shell, focus, exit and stale-choice checks.
- **Quit test, Dec 18:** A callback removed one of two stopping tabs during an
  `await`. Eight isolated repeats passed unchanged. Checking both IDs before
  yielding, then waiting for cancellation, passed ten focused repeats and the
  218-test suite. Only the [test](../Tests/FreehandWorkspaceTests/NewSessionTests.swift) changed.
- **Scheduled sessions, Dec 18–20:** A fictional loopback agent under Scheduler
  0.5.0 and Freehand 0.1.5 matched a completed ledger row to its session and
  excluded another profile without registration. Review caught missed refreshes
  at startup and after a transient read failure. The repair retained running IDs
  without stale badges. One status test failed once, then passed three isolated
  repeats and full runs unchanged. A fixture verified unread colors across
  relaunch; ScreenCaptureKit showed colors where AppKit rendered grayscale.
- **Schedules demo, Dec 30–31:** The Dec 30 suite passed 252 tests (195 Workspace,
  57 Core). Offscreen AppKit checks at 1020×680 and 760×440 exercised navigation,
  filtering and retention of a failed selection. Eleven model tests passed on
  Dec 31. Synthetic SwiftUI clicks covered cancellation, pause, resume, blocked
  catch-up and partial resume. Not a physical keyboard, VoiceOver, real timer,
  installation or provider check. See [FW-014](../tickets/014-schedules-demo.md#boundary-and-checks).

For input, link, catalog and status fixtures see [session internals](session-internals.md).
The [test sources](../Tests) are the case inventory. Automated checks alone
cannot establish native menu behavior, actual delivery or host authorization.

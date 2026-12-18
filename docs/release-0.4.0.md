# Freehand Workspace v0.4.0 — Scheduled sessions and Activity

**Source-only prerelease for macOS.** Download `Freehand-Workspace-0.4.0-source.zip` and `SHA256SUMS`. Verify the ZIP
with `shasum -a 256 -c SHA256SUMS`, then open the extracted folder and follow
the README. This is not a prebuilt or signed application. Use a macOS SDK and
Swift 6.2 or later. The first build fetches the pinned dependencies.

## See which scheduled sessions finished

When Freehand Scheduler records a scheduled run, the saved session can show
Running, Completed, Failed or Interrupted next to its age. Hover over the row
for the job ID, start time and available timing details. These details also
appear in its accessibility label. A live Workspace terminal takes priority.

The badge is Scheduler’s record, not an independent check of the process or
its work. Workspace reads compatible LaunchAgent configuration and run
metadata about every ten seconds. It doesn't start or modify jobs. Use the
same Freehand home and default Scheduler history location. Manual runs and
ambiguous matches don’t get a badge. See `tickets/013-scheduler-status.md`
for supported layouts and limits.

## Activity selections stay with the original run

An Activity item saved before a conversation exits cannot select a replacement
run of that same conversation. Reopen Activity to choose the new run. The
shared action is regression-tested; native menu tracking remains a manual check.

## Compatibility check

An isolated test using Freehand Scheduler 0.5.0 and Freehand 0.1.5 with a
simulated local provider produced one scheduled session from two due checks.
Workspace matched its ID and Completed outcome, ignored a different profile
and left the fixture’s ledger, configuration and LaunchAgent file unchanged.
No LaunchAgent installation was needed for this check.

## Known limits

For an on-disk session missing from the catalog, Workspace asks for up to three
catalog refreshes per uninterrupted appearance. A missed ledger read can reset
this count. These are catalog refreshes, not job retries. In a narrow window,
new-output marks still follow the selected tab when only its shell is visible.

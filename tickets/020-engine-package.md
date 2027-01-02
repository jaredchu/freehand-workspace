# FW-020 · Preview app and headless handoff

**Local test build only.** The [staging tool](../Packaging/stage_preview.py)
creates a separate `Freehand Workspace Preview.app` with an ad hoc signature,
not a release, installer or self-contained Python distribution.
It includes the Swift app, `freehand-script-scheduler` runner, reviewed
exporter, license notices and `0.5.2+workspace.2` Python modules.

**Preview can run real scripts.** In local mode, confirming [Review and
enable](022-native-schedules.md#workspace-controls) can register a launchd
job that runs outside the window with the account's privileges. Neither
opening the app nor reading schedules authorizes that action. The offline
Python compatibility checks below do not exercise this runner.

The packaged reader needs trusted Apple silicon Homebrew Python 3.14 at the path
below with SQLite deserialization support. It does not search PATH or fall
back to uv. Unbundled SwiftPM builds still use [the uv reader](016-schedules-view.md#operational-boundary).

Use trusted sources, a **fresh** private directory and a trusted, unmodified
SwiftPM build. Ad hoc signing checks consistency, not authorship or isolation.
Protect the app, interpreter and their parent directories from replacement.
Use `--demo` for GUI trials. Normal mode has full local edit, delete and resume
actions on the active Freehand home and may share pins and reopen state with
the ordinary app. Do not run both against the same profile. Even with a
disposable `FREEHAND_HOME`, **Read schedules** and
**Watch** still refer to the account's registry, not a separate sandbox.
The bridge uses `-ISB` with the packaged modules and reads only on request.
In Preview `--demo`, [draft review](014-schedules-demo.md#preview-engine-check)
uses the staged `draft` module and the same isolated Python interpreter to
parse synthetic, disabled inputs. The generated TOML is not written to disk.
Opening Schedules does not register, start, replace or retire any scheduler. Existing
writers do not gain events or runner health just because a new reader exists.

## Local Workspace

The main bundle and Preview use the same Scheduler modules and bridge
resources for **Read schedules** and **Watch**. Packaging a reader does not
change timer ownership. For the two exact app identifiers
`com.jaredchu.FreehandWorkspace` and `com.jaredchu.FreehandWorkspace.SchedulerPreview`,
package `Scheduler` and `FreehandWorkspace_ScheduleBridge.bundle` in
`Contents/Resources` before signing. Include the licenses. Use the matching
Release binary. Neither app falls back to uv on a missing reader or engine.
A trusted bundle, protected parent directories and the same external Homebrew
Python are required. The regular app does not acquire Preview draft storage
or validation. Ask still uses the separate Freehand installation on explicit send.

Test the local reader by adding `WORKSPACE_TEST_APP` pointing to the staged
main app alongside `WORKSPACE_TEST_PREVIEW` below. The bridge tests use the
bundle IDs and resources against a disposable draft; the signed local app was
separately launched with `--demo`. Neither check is an installed live run.
A test restore used the previous bundle. Disposable installs checked
normal replacement, changed app refusal, early and late reopening, keeping
the old app on immediate restart and swapping back on a simulated failure.

## Offline checks

**December 31 rehearsal caveat:** the legacy module loop in `rehearse.py`
requests `draft.py`, which the pinned 0.5.2 release does not contain. The
packaging check used a script copy excluding `draft` alongside `events`
and `health` **only when reconstructing 0.5.2**. All packaged modules were
still compared. Fix that loop and rerun the unmodified command below before
retiring this workaround. The current unmodified rehearsal fails at extraction.

From the repository root on macOS with Swift 6.2+, use a private disposable
`LAB` (absolute canonical path, owned by you, mode 0700) and `OLD` pointing
to a trusted local Scheduler Git checkout with the 0.5.2 commit available.
Use a new staging name for each build. Never point it at Applications.

```sh
set -eu
umask 077
: "${LAB:?fresh private test directory required}" "${OLD:?trusted legacy checkout required}"
mkdir "$LAB/profile" "$LAB/tmp"
export FREEHAND_HOME="$LAB/profile" TMPDIR="$LAB/tmp/"
PY=/opt/homebrew/opt/python@3.14/bin/python3.14
swift build -c release --scratch-path "$LAB/build" --disable-automatic-resolution
"$PY" -ISB Packaging/stage_preview.py "$LAB/build" "$LAB/preview"
export WORKSPACE_TEST_PREVIEW="$LAB/preview/Freehand Workspace Preview.app"
"$PY" -ISB "$WORKSPACE_TEST_PREVIEW/Contents/Resources/Scheduler" --help
"$PY" -ISB Packaging/rehearse.py "$WORKSPACE_TEST_PREVIEW" "$OLD"
SCHEDULE_TEST_FIXTURE="$(cd Tools && "$PY" -B test_schedule_snapshot.py)" swift test --scratch-path "$LAB/build" --disable-automatic-resolution
```

SwiftPM needs its locked dependencies available. The headless rehearsal needs
no network, launchd registration, provider or running Workspace. The opt-in
Swift test calls the production bridge with an isolated home and a single
draft. It checks both read modes and rejects an exporter without the engine.
It tests the current Swift bridge against staged resources, **not** the staged
executable. The stager rejects a binary missing the Preview identifier or
current exporter digest; these markers do not prove a matching build. The
check does not launch the app or use a real schedule. A failed stage can leave a
partial directory. Do not reuse or launch it.

## What rollback means here

The [rehearsal](../Packaging/rehearse.py) reads selected source blobs at
`ac1b814e27483dc87d17b214afcd2690f5fc023e` without checking out the tag.
It invokes one CLI at a time, changing only the executable source between
calls, never restoring an old ledger. Four synthetic Bash cases cover old →
new and new → old, success and exit 23. In each case both engines revisit
the spent slot, the second writes a fresh slot in the same ledger and the
first checks again. Markers, rows, events and SQLite integrity must agree.
A fake ACP job also exercises rollback to an old manual writer and return
to Preview without replacing the scheduled owner.

**December 31 check:** eight distinct Bash dispatches, none replayed. Fake
ACP and bridge checks passed. Strict signature verification passed and staging
refused an existing output. This checks disposable ledger compatibility, not
concurrent timer ownership, an installed bundle swap, real ACP or delivery.

Keep this compatibility test on disposable fixtures. It cannot establish
exclusive timer ownership or authorize installation, registration, activation
or retirement of any runtime. See [catalog tests](022-native-schedules.md#disabled-catalog-readiness)
for synthetic checks of the separate Swift path.

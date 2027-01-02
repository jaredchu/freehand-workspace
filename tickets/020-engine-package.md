# FW-020 · Preview app and headless handoff

**Local test build only.** The [staging tool](../Packaging/stage_preview.py)
creates a separate `Freehand Workspace Preview.app` with an ad hoc signature,
not a release, installer or self-contained Python distribution.
It includes the Swift app and script runner, Ask bridge, license notices and
only the Python modules needed for [demo validation](014-schedules-demo.md#preview-engine-check).
It does not package a Python scheduler, registry reader or execution adapter.

**Preview can run real scripts.** In local mode, confirming [Review and
enable](022-native-schedules.md#workspace-controls) can register a launchd
job that runs outside the window with the account's privileges. Neither
opening the app nor reading schedules authorizes that action. Only demo validation needs
Homebrew Python 3.14 at the path below. Ask uses the separate Freehand
installation on explicit Send.

Use trusted sources, a **fresh** private directory and a trusted, unmodified
SwiftPM build. Ad hoc signing checks consistency, not authorship or isolation.
Protect the app, interpreter and their parent directories from replacement.
Use `--demo` for GUI trials. Normal mode has full local edit, delete and resume
actions on the active Freehand home and may share pins and reopen state with
the ordinary app. Do not run both against the same profile. Even with a
disposable `FREEHAND_HOME`, script status is account-wide.

## Local Workspace

Stage the matching Release products and licenses with the tool below.
`ScheduleDemoValidator` includes only the package initializer, configuration and
draft parser. Preview demo validation uses isolated Python (`-ISB`) on
synthetic inputs. Script scheduling and monitoring use the Swift runner.
The former shared Python inventory reader and its handoff rehearsal are
retired. Historical checks below do not establish current operation.

A test restore used the previous bundle. Disposable installs checked
normal replacement, changed app refusal, early and late reopening, keeping
the old app on immediate restart and swapping back on a simulated failure.

## Offline checks

From the repository root on macOS with Swift 6.2+, use a private disposable
`LAB` (absolute canonical path, owned by you, mode 0700).
Use a new staging name for each build. Never point it at Applications.

```sh
set -eu
umask 077
: "${LAB:?fresh private test directory required}"
mkdir "$LAB/profile" "$LAB/tmp"
export FREEHAND_HOME="$LAB/profile" TMPDIR="$LAB/tmp/"
PY=/opt/homebrew/opt/python@3.14/bin/python3.14
swift build -c release --scratch-path "$LAB/build" --disable-automatic-resolution
"$PY" -ISB Packaging/stage_preview.py "$LAB/build" "$LAB/preview"
export WORKSPACE_TEST_PREVIEW="$LAB/preview/Freehand Workspace Preview.app"
swift test --scratch-path "$LAB/build" --disable-automatic-resolution
```

SwiftPM needs its locked dependencies available. The opt-in tests exercise
the demo validator against staged resources, not an installed app. The stager
checks the Ask digest and expected binary markers, not authorship. Never
reuse a partial output directory.

## What rollback means here

Historical only: a disposable rehearsal switched Python writers without
restoring an old ledger. The reference release lacked `draft.py`; the trial
excluded that file when reconstructing the old writer. This was not a test
of switching live timer ownership or downgrading Swift state.

**December 31 check:** eight distinct Bash dispatches, none replayed. Fake
ACP and bridge checks passed. Strict signature verification passed and staging
refused an existing output. This checks disposable ledger compatibility, not
concurrent timer ownership, an installed bundle swap, real ACP or delivery.

See [schedule checks](022-native-schedules.md#schedule-checks)
for synthetic checks of the separate Swift path.

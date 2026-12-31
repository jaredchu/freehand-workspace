# FW-020 · Preview app and headless handoff

**Local test build only.** The [staging tool](../Packaging/stage_preview.py)
creates a separate `Freehand Workspace Preview.app` with an ad hoc signature,
not a release, installer, self-contained Python distribution or timer service.
It carries the optimized Swift executable, reviewed exporter, license notices
and `0.5.2+workspace.2` Python modules. Only the Preview identifier selects
this engine. It needs trusted Apple silicon Homebrew Python 3.14 at the path
below with SQLite deserialization support. It does not search PATH or fall
back to uv. Ordinary builds still use [the uv reader](016-schedules-view.md#operational-boundary).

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

## Offline checks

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

**Next gate:** rehearse the actual disabled single-owner transition on a
fixture with explicit permission before any launchd work. Keep originals,
state paths and spent slots. Do not install, re-pin, enable, register a second
timer, remove the standalone runtime or archive its repository from this test.

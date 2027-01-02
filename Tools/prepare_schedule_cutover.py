"""Private review catalog of one complete timer registry. Never activates, edits or runs a timer.

python3 -B Tools/prepare_schedule_cutover.py (--output /new/private.json | --summary) [--holds /private/holds.json]
    [--report-timeouts /private/timeouts.json]

Every registry row is kept and disabled. The catalog is not an approval, a grant or an
execution plan, and a row without blockers is not thereby ready to migrate. Holds are a
private (0600) JSON object of registry id to reason; a missing hold is never approval.

Document agents are checked with the engine's own read-only input checks, in the environment
of their pinned plist. Reports are checked only if --report-timeouts is given: a private (0600)
JSON object of registry id to {"plistSha256": registered digest, "timeoutSeconds": 1 to 43200}.
That check looks up the mounted volume and directory metadata, never the reports. Both describe
this moment only. Each run repeats its own checks, and nothing here proves that a run will succeed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import uuid
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Scheduler"
PROMPT_LIMIT = 64 * 1024  # Same as the engine's prompt limit.
WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
SCHEDULER_MODES = {"native": "native-agent", "agent": "document-agent",
                   "workspace": "workspace-actions", "report": "prompt-report"}
KIND_MODES = {"script": "local-bash", "local-timer": "external-report", "draft": "draft"}
MODES = {*SCHEDULER_MODES.values(), *KIND_MODES.values(), "unverified"}

HOLD = "owner hold"
ADAPTER = "native report adapter not ready"
TIMEOUT = "report timeout missing or not bound to the registered plist"
INPUTS = "prompt or other inputs not pinned or not verified"
SOURCE_BLOCKERS = {"matched": None, "drift": "source drift", "unavailable": "source unavailable",
                   "changed": "source changed during inspection", "not-installed": "draft was never installed"}
TIMER_BLOCKERS = {"disabled": None, "not-checked": None, "active": "old timer still active",
                  "drift": "old timer state inconsistent", "unknown": "old timer state unknown"}
BLOCKERS = {HOLD, ADAPTER, TIMEOUT, INPUTS, *SOURCE_BLOCKERS.values(), *TIMER_BLOCKERS.values()} - {None}
NETWORK_VOLUME = ("volumes", "nas")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def repository_engine():
    """Import the engine from this checkout only, without writing bytecode."""
    sys.dont_write_bytecode = True
    if str(SOURCE) not in sys.path:
        sys.path.insert(0, str(SOURCE))
    from freehand_scheduler import local_script
    require(Path(local_script.__file__).resolve().is_relative_to(SOURCE), "Scheduler source is not from this checkout")
    return local_script


# ---------------------------------------------------------------- inspection

def check_prompt(engine, config):
    """The engine checks a native prompt pin only at launch, so compare it here. Never return its text."""
    job = config.jobs[0]
    path = config.path.parent / job.prompt_file.expanduser()
    payload = engine.read_pinned(path, "Native prompt", PROMPT_LIMIT, private=False)
    if hashlib.sha256(payload).hexdigest() != job.prompt_sha256:
        raise engine.Drift("native prompt digest differs from its pin")


def inspect(engine, entry):
    """Return (source state, detail, verified source). Engine details contain no paths or content."""
    try:
        if entry.kind == "draft":
            try:
                os.lstat(engine.plist_path(entry))
            except FileNotFoundError:
                return "not-installed", None, None
            return "drift", "a plist exists for a draft entry", None
        source = engine.verify(entry)
        if entry.kind == "scheduler" and source.jobs[0].mode == "native":
            check_prompt(engine, source)
    except (engine.Drift, engine.Unavailable) as exc:
        return "drift" if isinstance(exc, engine.Drift) else "unavailable", str(exc), None
    except (OSError, ValueError, RuntimeError):
        return "unavailable", "verification unavailable", None
    return "matched", None, source


def is_local(path):
    """False for the network volume in any spelling. Checks the text first, then where links lead."""
    for resolve in (os.path.normpath, os.path.realpath):
        parts = [part.casefold() for part in Path(resolve(path)).parts]
        if NETWORK_VOLUME in zip(parts, parts[1:]):  # Anywhere: /System/Volumes/Data has the same volumes.
            return False
    return True


def check_agent(engine, entry, source):
    """Repeat the claimed runner's checks up to, but not including, its launch. Starts no helper or provider."""
    import tomllib
    from freehand_scheduler import __main__ as runner, claimed_workload as claimed
    from freehand_scheduler.config import parse_config

    claimed.registered_entry(entry.kind, entry.label, entry.config, entry.config_sha256, entry.id)
    runtime = claimed.source_runtime(claimed.installed_plist(entry))
    payload = claimed.approved_bytes(entry.kind, entry.config, entry.config_sha256)
    with claimed.applied(runtime):
        config = parse_config(tomllib.loads(payload.decode("utf-8")), entry.config)
        # engine.verify parsed a second read of the file. Only these pinned bytes count.
        require((config.jobs, config.zone.key, config.catch_up)
                == (source.jobs, source.zone.key, source.catch_up), "Config changed after verification")
        job = config.jobs[0]
        runner.check_executable(config)
        # Below these roots the engine opens documents, skills and targets without following links.
        roots = (config.path, config.state_directory, config.freehand, runner.freehand_profile() / "config.json",
                 runner.expand_job_path(config, job, job.working_directory, "working directory"),
                 runner.expand_job_path(config, job, job.prompt_file, "prompt file"))
        require(all(map(is_local, roots)), "Inputs must be on local storage")
        runner.check_files(config)
        runner.read_prompt(config, job)


def check_report(engine, entry):
    """Check the pinned command, then the volume, then directory metadata. Never opens or lists a report."""
    from freehand_scheduler import claimed_report, workspace_dispatch

    command = claimed_report.read_command(engine.verify_plist(entry))
    directory, python = entry.report_directory, command.argv[0]
    require(claimed_report.MOUNT in directory.parents and ".." not in directory.parts, "Unexpected destination")
    require(workspace_dispatch.expected_uuid(claimed_report.MOUNT, command.argv) is not None, "Unsupported command")
    require(is_local(python) and os.path.isfile(python) and os.access(python, os.X_OK), "Interpreter unavailable")
    require(is_local(command.directory) and os.path.isdir(command.directory), "Working directory unavailable")
    require(claimed_report.destination_ready(entry, command, workspace_dispatch.verified_volume),
            "Volume or destination not verified")
    engine.check_owned(os.lstat(directory), "Report directory")
    require(os.access(directory, os.W_OK | os.X_OK), "Report directory is not writable")


def prerequisites_met(engine, entry, timer, inspected, seconds):
    """True only if this row's read-only checks all passed. Reasons are dropped: they can name private paths."""
    state, _, source = inspected
    if state != "matched":
        return False
    from freehand_scheduler.claimed_report import NotRun
    try:
        if entry.kind == "scheduler" and source.jobs[0].mode == "agent":
            check_agent(engine, entry, source)
        elif entry.kind == "local-timer" and seconds is not None and timer == "disabled":
            check_report(engine, entry)
        else:
            return False
    except (NotRun, engine.Drift, engine.Unavailable, OSError, KeyError, TypeError, ValueError, RuntimeError):
        return False
    return True


def sample(engine, entry, seconds):
    timer = "not-checked"  # Drafts are always blocked as uninstalled or drifted.
    if entry.kind != "draft":
        try:
            timer = engine.classify(engine.probe(entry, reviewed=True))
        except (OSError, ValueError):
            timer = "unknown"
    inspected = inspect(engine, entry)
    return timer, inspected, prerequisites_met(engine, entry, timer, inspected, seconds)


# ---------------------------------------------------------------- catalog

def declared(entry, job):
    """What the old config declares. Not a source state and not authorization for a replacement."""
    if job is None:
        return None
    if entry.kind == "script":
        return {"enabled": job.enabled, "commands": job.allow_script}
    return {"enabled": job.enabled, "commands": job.allow_user_commands, "memory": job.memory,
            "writeFiles": len(job.write_files), "maintenance": job.maintenance is not None,
            "actions": len(job.actions)}


def describe(entry, before, after, hold, seconds, timeouts_supplied):
    timer, (state, detail, source), ready = after
    ready = ready and before[2]
    if before[0] != timer:
        timer = "unknown"
    if before[1] != after[1]:
        state, detail, source = "changed", None, None
    job = None
    if source is not None and entry.kind in ("scheduler", "script"):
        job = source.jobs[0] if entry.kind == "scheduler" else source
    mode = KIND_MODES.get(entry.kind) or (SCHEDULER_MODES[job.mode] if job else "unverified")
    pins = {"plist": entry.plist_sha256, "config": entry.config_sha256,
            "script": job.sha256 if job and entry.kind == "script" else None,
            "prompt": job.prompt_sha256 if job and entry.kind == "scheduler" else None}
    unmet = None  # Only document agents and reports can ever be ready.
    if not ready and entry.kind == "local-timer":
        unmet = TIMEOUT if timeouts_supplied and seconds is None else ADAPTER
    elif not ready and mode in ("document-agent", "workspace-actions", "prompt-report"):
        unmet = INPUTS
    blockers = [SOURCE_BLOCKERS[state], TIMER_BLOCKERS[timer], unmet, HOLD if hold is not None else None]
    return {"id": entry.id,
            "migrationId": str(uuid.uuid5(uuid.NAMESPACE_URL, f"io.freehand-scheduler/registry/{entry.id}")),
            "label": entry.label, "kind": entry.kind, "mode": mode, "disabled": True,
            "cadence": {"weekdays": [WEEKDAYS[day] for day in entry.weekdays], "at": f"{entry.at:%H:%M}",
                        "timezone": entry.zone.key},
            "graceMinutes": int(entry.catch_up.total_seconds() // 60) or None,
            "timeoutSeconds": job.timeout_seconds if job else seconds if ready else None,
            "config": str(entry.config) if entry.config else None,
            "pins": {name: pin for name, pin in pins.items() if pin},
            "source": {"state": state, "detail": detail}, "timer": timer,
            "declaredAuthorization": declared(entry, job),
            "ownerApproval": "not recorded", "ownerHold": hold,
            "blockers": [blocker for blocker in blockers if blocker]}


def check_holds(holds, ids):
    require(isinstance(holds, dict), "Holds must be a JSON object of registry id to reason")
    require(holds.keys() <= ids, "Holds name an id that is not in the registry")
    require(all(isinstance(reason, str) and reason.strip() and len(reason) <= 500 and reason.isprintable()
                for reason in holds.values()), "Each hold reason must be 1–500 printable characters on one line")


def check_timeouts(timeouts, entries):
    require(isinstance(timeouts, dict), "Report timeouts must be a JSON object of registry id to timeout")
    require(timeouts.keys() <= {entry.id for entry in entries if entry.kind == "local-timer"},
            "Report timeouts name an id that is not a registered report")
    require(all(isinstance(item, dict) and item.keys() <= {"plistSha256", "timeoutSeconds"}
                for item in timeouts.values()), "Each report timeout accepts only plistSha256 and timeoutSeconds")


def report_timeout(engine, entry, timeouts):
    """The supplied seconds if they are usable and bound to this exact registered plist, else None."""
    item = (timeouts or {}).get(entry.id, {})
    seconds = item.get("timeoutSeconds")
    usable = (type(seconds) is int and 1 <= seconds <= engine.MAX_TIMEOUT
              and entry.plist_sha256 is not None and item.get("plistSha256") == entry.plist_sha256)
    return seconds if usable else None


def load(engine):
    try:
        return tuple(engine.load_registry())
    except OSError as exc:
        raise ValueError(f"Registry unavailable ({type(exc).__name__})") from None


def build(engine, holds=None, timeouts=None):
    """Map one complete registry to disabled review rows. Read-only; writes and prints nothing."""
    entries = load(engine)
    require(entries, "Registry has no timers")
    ids = {entry.id for entry in entries}
    require(len(ids) == len(entries) == len({entry.label for entry in entries}),
            "Registry contains duplicate ids or labels")
    check_holds({} if holds is None else holds, ids)
    check_timeouts({} if timeouts is None else timeouts, entries)
    seconds = {entry.id: report_timeout(engine, entry, timeouts) for entry in entries}
    # Two complete passes: a source edited while the set is read is held, not half-described.
    before = [sample(engine, entry, seconds[entry.id]) for entry in entries]
    after = [sample(engine, entry, seconds[entry.id]) for entry in entries]
    require(load(engine) == entries, "Registry changed during inspection")
    return {"schema": 1, "purpose": "Review only. Not an approval, grant or execution plan.",
            "holdsSupplied": holds is not None, "count": len(entries),
            "rows": [describe(entry, first, second, (holds or {}).get(entry.id),
                              seconds[entry.id], timeouts is not None)
                     for entry, first, second in zip(entries, before, after)]}


def summary(catalog):
    """Counts over closed vocabularies only: no ids, labels, paths, pins, details or reasons."""
    rows = catalog["rows"]
    require(len(rows) == catalog["count"] and all(row["disabled"] is True for row in rows),
            "Catalog must keep every row disabled")

    def tally(values, allowed):
        counts = Counter(values)
        require(counts.keys() <= set(allowed), "Catalog contains an unexpected value")
        return dict(sorted(counts.items()))

    return {"schema": 1, "rows": len(rows), "disabled": len(rows),
            "blocked": sum(bool(row["blockers"]) for row in rows),
            "modes": tally((row["mode"] for row in rows), MODES),
            "sources": tally((row["source"]["state"] for row in rows), SOURCE_BLOCKERS),
            "timers": tally((row["timer"] for row in rows), TIMER_BLOCKERS),
            "blockers": tally((blocker for row in rows for blocker in row["blockers"]), BLOCKERS)}


# ---------------------------------------------------------------- CLI

def read_map(engine, path, what):
    def unique(pairs):
        require(len(dict(pairs)) == len(pairs), "duplicate")
        return dict(pairs)

    if path is None:
        return None
    payload = engine.read_private(path, what, 64 * 1024, private=True)
    try:
        found = json.loads(payload.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise ValueError(f"{what} must be valid UTF-8 JSON without duplicate ids") from None
    require(isinstance(found, dict), f"{what} must be a JSON object")  # A null file is not an omitted one.
    return found


def write_private(engine, path, catalog):
    """Create one new 0600 file. Never replace anything or follow a link."""
    require(path.is_absolute() and Path(os.path.realpath(path.parent)) == path.parent,
            "Output requires an absolute path without symlinks or relative parts")
    require(not path.is_relative_to(ROOT), "Output must be outside this checkout")
    engine.check_owned(os.lstat(path.parent), "Output directory")
    payload = (json.dumps(catalog, indent=2, ensure_ascii=False, allow_nan=False) + "\n").encode("utf-8")
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except FileExistsError:
        raise ValueError("Output already exists; choose a new file") from None
    try:
        with os.fdopen(fd, "wb") as target:
            os.fchmod(target.fileno(), 0o600)
            target.write(payload)
            target.flush()
            os.fsync(target.fileno())
    except BaseException:
        os.unlink(path)  # Only the partial file created above.
        raise


def main(argv=None, engine=None):
    parser = argparse.ArgumentParser(description="Catalog the timer registry for review. Activates nothing.",
                                     allow_abbrev=False)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--output", type=Path, help="new absolute path for the private catalog (0600)")
    target.add_argument("--summary", action="store_true", help="print redacted counts only")
    parser.add_argument("--holds", type=Path, help="absolute path of a private JSON object of id to hold reason")
    parser.add_argument("--report-timeouts", type=Path,
                        help="absolute path of a private JSON object of report id to plistSha256 and timeoutSeconds; "
                             "also checks the report volume and directory metadata")
    args = parser.parse_args(argv)
    try:
        engine = engine or repository_engine()
        catalog = build(engine, read_map(engine, args.holds, "Holds"),
                        read_map(engine, args.report_timeouts, "Report timeouts"))
        counts = summary(catalog)
        if args.output:
            write_private(engine, args.output, catalog)
    except ImportError:
        message = "Python 3.11+ and this checkout's Scheduler source are required"
    except OSError as exc:
        message = f"Input or output unavailable ({type(exc).__name__})"
    except ValueError as exc:
        message = re.sub(r"[\x00-\x1f\x7f-\x9f]", "", str(exc))
    else:
        print(json.dumps(counts, indent=2) if args.summary else
              f"Wrote a private review catalog: {counts['rows']} disabled rows, {counts['blocked']} blocked")
        return 0
    print(f"prepare-schedule-cutover: {message}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())

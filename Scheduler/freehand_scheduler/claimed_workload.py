"""Run one slot already claimed by the native scheduler through the existing engine.

Native code owns calendars and claims. This adapter only checks that the approved config and
slot still match the one registered, installed and paused old LaunchAgent of the same job,
then calls the ordinary scheduled dispatch.
It guards one owner against accidental overlap. It does not authenticate its caller.
"""
from __future__ import annotations

import contextlib
import hashlib
import io
import os
import re
import sqlite3
import sys
import tomllib
import unicodedata
from collections.abc import Iterator, Mapping
from datetime import datetime
from pathlib import Path

from . import __main__ as engine
from . import local_script as ls
from .config import JOB_ID, ZONE_NAME, due_slot, parse_config

NOT_RUN = 3
MAX_CONFIG = 1024 * 1024  # Scheduler configs, as in local_script.verify_scheduler.
SLOT = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00Z")
# The only installed plist variables the run keeps. Others (PYTHONPATH, locale, SDK, secrets) are ignored.
RUNTIME = ("PATH", "FREEHAND_HOME", "TZ", "HOME")
# RuntimeError: a home directory in the config cannot be resolved.
INVALID = (OSError, KeyError, TypeError, ValueError, RuntimeError)


def need(condition: bool, reason: str) -> None:
    if not condition:
        raise ls.NotRun(reason)


def claimed_slot(environ: Mapping[str, str]) -> tuple[str, datetime]:
    job_id, slot = environ.get("SCHEDULED_JOB", ""), environ.get("SCHEDULED_SLOT", "")
    need(bool(JOB_ID.fullmatch(job_id)), "SCHEDULED_JOB is missing or invalid")
    need(bool(SLOT.fullmatch(slot)), "SCHEDULED_SLOT must be a UTC minute, YYYY-MM-DDTHH:MM:00Z")
    try:
        return job_id, datetime.fromisoformat(slot)
    except ValueError:
        raise ls.NotRun("SCHEDULED_SLOT is not a real time") from None


def approved_bytes(kind: str, path: Path, digest: str) -> bytes:
    """Read once. The parsed job comes from these exact bytes; the path is never reopened."""
    script = kind == "script"
    try:
        payload = ls.read_private(path, "Config", ls.MAX_CONFIG if script else MAX_CONFIG, private=script)
    except ValueError as exc:
        raise ls.NotRun(str(exc)) from None
    except OSError:
        raise ls.NotRun("Config is missing or unreadable") from None
    need(hashlib.sha256(payload).hexdigest() == digest, "Config does not match its approved SHA-256")
    return payload


def path_key(path: Path) -> str:
    """Lexical key: the default macOS volume ignores case and Unicode normalization."""
    return unicodedata.normalize("NFC", os.path.normpath(path)).casefold()


def same_config(left: Path, right: Path) -> bool:
    """Compare spelling first, then the file itself, which also finds symlinks and hard links."""
    if path_key(left) == path_key(right):
        return True
    try:
        return os.path.samefile(left, right)
    except OSError:  # A missing or unreachable sibling is not evidence of a duplicate.
        return False


def registered_entry(kind: str, label: str, path: Path, digest: str, job_id: str) -> ls.Entry:
    """Return the one registry entry that binds this job to exactly these approved arguments."""
    try:
        entries = ls.load_registry()
    except INVALID:
        raise ls.NotRun("the timer registry is missing or invalid; use list for details") from None
    entry = ls.find(entries, job_id)
    need(entry is not None, "the claimed job is not a registered timer")
    need(entry.kind == kind, "the claimed job is registered as another kind")
    need(entry.label == label, "the label is not the one registered for the claimed job")
    need(entry.config == path and entry.config_sha256 == digest,
         "the registered config path or SHA-256 is not the approved one")
    need(sum(e.config is not None and same_config(e.config, path) for e in entries) == 1,
         "the registry lists this config more than once")
    return entry


def installed_plist(entry: ls.Entry) -> dict:
    config = str(entry.config)
    tail = ["--config", config, "launchd-tick"] if entry.kind == "scheduler" else ["script-tick", config]
    try:
        plist = ls.verify_plist(entry)
        ls.program_tail(plist, tail)
    except (ls.Drift, ls.Unavailable) as exc:  # These messages never contain paths or command text.
        raise ls.NotRun(f"the installed old LaunchAgent is not verified: {exc}") from None
    return plist


def source_runtime(plist: dict) -> dict[str, str]:
    """Select the allowlisted variables of the verified plist. A malformed value refuses the run."""
    variables = plist.get("EnvironmentVariables", {})
    need(isinstance(variables, dict), "the old LaunchAgent environment is invalid")
    runtime = {key: variables[key] for key in RUNTIME if key in variables}
    for key, value in runtime.items():
        valid = isinstance(value, str) and not ls.CONTROL.search(value)
        if valid and key == "TZ":
            valid = bool(ZONE_NAME.fullmatch(value))
        elif valid:
            valid = all(map(os.path.isabs, value.split(os.pathsep) if key == "PATH" else [value]))
        need(valid, f"the old LaunchAgent has an unsupported {key} value")
    return {"PATH": ls.SAFE_PATH, **runtime}  # SAFE_PATH is also launchd's own default.


@contextlib.contextmanager
def applied(runtime: dict[str, str]) -> Iterator[None]:
    """Give the engine the old timer's variables, not the caller's. Only HOME may stay inherited."""
    previous = {key: os.environ.get(key) for key in RUNTIME}

    def assign(values: Mapping[str, str | None]) -> None:
        for key, value in values.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    try:
        assign({key: runtime.get(key, previous["HOME"] if key == "HOME" else None) for key in RUNTIME})
        yield
    finally:
        assign(previous)


def legacy_paused(entry: ls.Entry) -> bool:
    """True only when launchd reports this label both unloaded and disabled. Read-only and bounded."""
    return ls.probe(entry, reviewed=True) == ls.Probe(False, None, False, True)


def run(kind: str, label: str, config_file: str, digest: str, *,
        environ: Mapping[str, str] | None = None, now: datetime | None = None) -> int:
    """Return 0 or 1 for a run that was started; raise NotRun for a refusal.

    Tests may fix `now`. The command never does, so every later window check reads the real clock.
    """
    need(kind in ("scheduler", "script"), "Unsupported workload kind")
    need(label.startswith(ls.LABEL_PREFIX) and bool(JOB_ID.fullmatch(label.removeprefix(ls.LABEL_PREFIX))),
         "Invalid old LaunchAgent label")
    need(bool(re.fullmatch(r"[a-f0-9]{64}", digest)), "Invalid approved SHA-256")
    job_id, slot = claimed_slot(os.environ if environ is None else environ)
    path = Path(config_file)
    need(str(path) == config_file, "Config path must be canonical")
    payload = approved_bytes(kind, path, digest)
    entry = registered_entry(kind, label, path, digest, job_id)
    runtime = source_runtime(installed_plist(entry))
    with applied(runtime):  # Before parsing: a config may find Freehand through PATH or HOME.
        return dispatch(entry, payload, slot, now)


def dispatch(entry: ls.Entry, payload: bytes, slot: datetime, now: datetime | None) -> int:
    script = entry.kind == "script"
    try:
        if script:
            job = ls.parse(payload, entry.config)
            jobs, calendar, zone, grace = (job,), job.calendar_job(), job.zone, job.grace
        else:
            config = parse_config(tomllib.loads(payload.decode("utf-8")), entry.config)
            jobs, zone, grace = config.jobs, config.zone, config.catch_up
            job = calendar = jobs[0]
    except INVALID:
        raise ls.NotRun("Config failed validation for this kind") from None
    need(len(jobs) == 1 and job.id == entry.id, "Config must define exactly the claimed job")
    need(job.enabled, "the job is disabled")
    need((job.at, tuple(sorted(job.weekdays)), zone.key, grace)
         == (entry.at, entry.weekdays, entry.zone.key, entry.catch_up), "Config schedule differs from the registry")
    # The engine checks the slot again. This avoids opening project files for a wrong or late slot.
    need(due_slot(calendar, now or ls.utcnow(), zone, grace) == slot,
         "the claimed slot is not the eligible scheduled slot")
    try:
        # Read-only. Finds changed pins, trust or inputs before the ledger is touched; the run repeats them.
        if script:
            ls.read_script(job)
        else:
            engine.check_files(config)
    except INVALID:
        raise ls.NotRun("job inputs failed validation; use check or script-check for details") from None
    need(legacy_paused(entry), "the old LaunchAgent is not confirmed disabled and unloaded")
    if script:
        return ls.tick(entry.config, now=now, claimed=(job, slot))
    return engine.execute(config, now=now, claimed=(job.id, slot))


def command(args) -> int:
    def report() -> int:
        try:
            # Engine messages can quote private errors. They stay in the ledger.
            with contextlib.redirect_stderr(io.StringIO()):
                code = run(args.kind, args.legacy_label, args.config_file, args.config_sha256)
        except ls.NotRun as exc:
            print(f"claimed-workload: not run: {exc}", file=sys.stderr)
            return NOT_RUN
        except (*INVALID, sqlite3.Error):
            # Raised by the engine around its ledger, possibly after the claim: never call it a refusal.
            print("claimed-workload: outcome not confirmed; see the job ledger", file=sys.stderr)
            return 1
        print("claimed-workload: " + ("succeeded" if code == 0 else "failed; see the job ledger"), file=sys.stderr)
        return code
    return ls.redacted(report)

"""Metadata-only snapshot for Workspace. Not a scheduler entry point."""

import json
import os
import re
import sqlite3
import stat
import sys
from contextlib import closing
from datetime import UTC, datetime
from importlib.metadata import version


class UnsupportedEngine(Exception):
    pass


def stamp(value):
    return int(value.timestamp()) if value is not None else None


def recorded(value):
    # Both 0.5.2 writers persist canonical UTC timestamps. Never forward database text.
    date = datetime.fromisoformat(value)
    if date.tzinfo != UTC or date.isoformat(timespec="microseconds") != value:
        raise ValueError
    return date


def fingerprint(path):
    for item, kind in ((path.parent, stat.S_ISDIR), (path, stat.S_ISREG)):
        info = item.lstat()
        if not kind(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise ValueError
    if info.st_nlink != 1 or not 0 < info.st_size <= 256 * 1024 * 1024:
        raise ValueError
    for suffix in ("-wal", "-shm", "-journal"):
        try:
            path.with_name(path.name + suffix).lstat()
        except FileNotFoundError:
            continue
        raise ValueError
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def watch_database(path, before):
    # Never ask SQLite to open a live file, even with immutable=1. The runner
    # must not see a reader lock or an observer-created journal. Only inspect
    # bounded, stable rollback-mode images inside this short-lived process.
    if before[2] > 16 * 1024 * 1024 or not hasattr(sqlite3.Connection, "deserialize"):
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if (info.st_dev, info.st_ino) != before[:2] or not stat.S_ISREG(info.st_mode):
            raise ValueError
        image = stream.read(before[2] + 1)
    if (len(image) != before[2] or image[:16] != b"SQLite format 3\0" or
            image[18:20] != b"\x01\x01" or fingerprint(path) != before):
        raise ValueError
    return image


def stages(db, job_id, row, now, kind):
    if db.execute("SELECT type FROM sqlite_schema WHERE name='run_events'").fetchall() != [("table",)]:
        return []  # legacy writer
    # Bind all four identity fields before lowering timestamp precision for Swift.
    rows = db.execute("SELECT stage, recorded_at FROM run_events WHERE job_id=? AND slot=? "
                      "AND trigger='scheduled' AND started_at=? ORDER BY rowid LIMIT 6",
                      (job_id, row[0], row[1])).fetchall()
    sequence = [name for name, _ in rows]
    if kind == "script":
        allowed = [["scriptVerified", "scriptSpawned"]]
    else:
        prefix = ["promptRead", "sessionCreated", "promptSent"]
        allowed = [prefix + ["firstTool", "firstText"], prefix + ["firstText", "firstTool"]]
        if len(sequence) > 1 and not row[4]:
            return []
    if not any(sequence == order[:len(sequence)] for order in allowed):
        return []
    times = [recorded(at) for _, at in rows]
    bounds = [recorded(row[1]), *times]
    if row[2] is not None:
        bounds.append(recorded(row[2]))
    if bounds != sorted(bounds):
        return []
    # Keep the earlier prefix when a writer advances during the inventory scan.
    return [{"stage": name, "at": stamp(at)} for name, at in zip(sequence, times) if at <= now]


# An error is untrusted text, not a command, a path to open or a diagnosis.
# Keep the vocabulary closed; unknown messages do not invalidate the outcome.
def failure_details(db, job_id, kind, row):
    try:
        errors = db.execute(
            "SELECT CASE WHEN typeof(error)='text' AND length(CAST(error AS BLOB)) <= 1024 "
            "THEN error END FROM runs WHERE job_id=? AND slot=? AND trigger='scheduled' "
            "AND started_at=? AND finished_at=? AND status='failed' LIMIT 2",
            (job_id, row[0], row[1], row[2])).fetchall()
    except sqlite3.Error:
        return {}
    if len(errors) != 1 or not (message := errors[0][0]) or any(c in message for c in "\x00\r\n"):
        return {}
    if kind == "script":
        if match := re.fullmatch(r"Exit status ([1-9][0-9]{0,2})", message):
            code = int(match[1])
            return {"exitCode": code} if code <= 255 else {}
        reason = {"Grace window ended before launch": "late",
                  "Timed out; process group stopped": "timeout",
                  f"{job_id}: script does not match approved SHA-256": "scriptPin"}.get(message)
    else:
        if message == f"{job_id}: native prompt does not match approved SHA-256":
            reason = "promptPin"
        elif message == "Evidence helper does not match the approved SHA-256":
            reason = "helperPin"
        elif message.startswith(f"{job_id}: missing read source: ") and not message.endswith(": "):
            reason = "missingSource"
        elif re.fullmatch(r"Invalid input: [a-zA-Z0-9_-]{1,128}", message):
            reason = "invalidInput"
        elif re.fullmatch(r".+ must contain exactly one 'Latest reviewed cursor [*][*]N[*][*]'", message):
            reason = "cursor"
        else:
            return {}
    return {"reason": reason} if reason else {}


def latest(directory, job_id, now, watch=False, kind="scheduler", probe_runner=None, previous=None):
    """Only inspect a stable, local 0.5.2 ledger; do not create locks or sidecars."""
    path = directory / "runs.sqlite3"
    before = fingerprint(path)
    image = watch_database(path, before) if watch else None
    uri = ":memory:" if watch else path.as_uri() + "?mode=ro&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=0)) as db:
        if watch:
            db.deserialize(image)
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 1024 * 1024)
        db.set_progress_handler(lambda: 1, 200_000)
        if db.execute("SELECT type FROM sqlite_schema WHERE name='runs'").fetchall() != [("table",)]:
            raise ValueError
        session = ", session_id IS NOT NULL AND session_id != ''" if watch else ""
        rows = db.execute(f"SELECT slot, started_at, finished_at, status{session} FROM runs "
                         "WHERE job_id=? AND trigger='scheduled' ORDER BY started_at DESC, slot DESC LIMIT 4",
                          (job_id,)).fetchall()
        row = rows[0] if rows else None
        events = []
        runner = None
        details = failure_details(db, job_id, kind, row) if row and row[3] == "failed" else {}
        if row and watch:
            try:
                events = stages(db, job_id, row, now, kind)
                if events and row[3] == "running" and probe_runner is not None:
                    runner = probe_runner(db, (job_id, row[0], "scheduled", row[1]), before[:2])
            except (ValueError, TypeError, OverflowError, sqlite3.Error):
                pass  # Optional events must not obscure the authoritative attempt.
    if fingerprint(path) != before:
        raise ValueError
    if row is None:
        return None
    result = outcome(row, now)
    result.update(details)
    if previous is not None:
        last = result['started']
        slots = {result['slot']}
        for older in rows[1:]:
            try:
                prior = outcome(older, now)
            except (TypeError, ValueError, OverflowError):
                break
            if prior['started'] > last or prior['slot'] in slots:
                break
            previous.append(prior)
            last = prior['started']
            slots.add(prior['slot'])
    if events:
        result["events"] = events
    if runner in ("present", "suspended", "gone"):
        result["runner"] = runner
    if watch and row[4]:
        result["sessionRecorded"] = True
    return result


def outcome(row, now):
    slot, start = recorded(row[0]), recorded(row[1])
    end = recorded(row[2]) if row[2] is not None else None
    status = row[3]
    if (status not in ("running", "failed", "succeeded", "interrupted") or
            (status == "running") != (end is None) or not slot <= start <= (end or now) <= now):
        raise ValueError
    return {"slot": stamp(slot), "started": stamp(start), "finished": stamp(end), "status": status}


def observe(engine, entry, now, watch=False, probe_runner=None):
    row = {"id": entry.id, "kind": entry.kind, "timezone": entry.zone.key,
           "weekdays": list(entry.weekdays), "at": entry.at.strftime("%H:%M"),
           "graceMinutes": int(entry.catch_up.total_seconds() // 60),
           "configuration": "unknown", "history": "unknown"}
    if entry.kind == "draft":
        return row
    slot = engine.last_slot(entry, now)
    row.update(nominal=stamp(slot), nextNominal=stamp(engine.next_slot(entry, now)))
    # probe resolves the registry label alias. A launchd process is not a job attempt.
    try:
        timer = engine.probe(entry)
        row.update(loaded=timer.loaded, disabled=timer.disabled, pathMatches=timer.path_ok)
    except (OSError, ValueError):
        pass
    try:
        source = engine.verify(entry)
    except engine.Drift as exc:
        row["configuration"] = "drift"
        pin = {"plist digest differs from registry": "plist",
               "config digest differs from registry": "config",
               "script digest differs from its pin": "script"}.get(str(exc))
        if pin:
            row["mismatch"] = pin
        return row
    except (engine.Unavailable, OSError, ValueError):
        return row
    row["configuration"] = "matched"
    paused = row.get("loaded") is False and row.get("disabled") is True
    enabled = row.get("loaded") is True and row.get("disabled") is False and row.get("pathMatches") is True
    if not (paused or (watch and enabled)):
        return row
    try:
        if entry.kind == "local-timer":
            if slot is not None:
                result = engine.report_outcome(entry, slot)
                if result in ("published", "held", None):
                    row["history"] = result or "noReceipt"
        else:
            previous = []
            attempt = latest(source.state_directory, entry.id, now, watch, entry.kind, probe_runner, previous)
            if previous:
                row['previous'] = previous
            if attempt and entry.kind != "scheduler":
                attempt.pop("sessionRecorded", None)
            row.update(latest=attempt, history="recorded" if attempt else "noRecord")
    except (OSError, OverflowError, TypeError, ValueError, sqlite3.Error):
        pass  # Missing, changing or unreadable evidence is not an empty history.
    try:
        after = engine.probe(entry)
        # A process can finish during a sample without changing registration.
        if watch:
            if (after.loaded, after.disabled, after.path_ok) == (timer.loaded, timer.disabled, timer.path_ok):
                return row
        elif after == timer:
            return row
    except (OSError, ValueError):
        pass
    row.pop("latest", None)
    row.pop("previous", None)
    row.update(history="unknown", loaded=None, disabled=None, pathMatches=None)
    return row


def snapshot(engine, now, watch=False, probe_runner=None):
    entries = engine.load_registry()
    jobs = [observe(engine, entry, now, watch, probe_runner) for entry in entries]
    if entries != engine.load_registry():
        raise ValueError
    return {"schema": 1, "observed": stamp(now), "jobs": jobs}


def installed_snapshot(watch=False):
    engine_version = version("freehand-scheduler")
    if engine_version not in ("0.5.2", "0.5.2+workspace.1", "0.5.2+workspace.2"):
        raise UnsupportedEngine
    from freehand_scheduler import local_script
    probe = None
    if watch and engine_version == "0.5.2+workspace.2":
        from freehand_scheduler.health import sample
        probe = sample
    return snapshot(local_script, datetime.now(UTC), watch, probe)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--watch-sample"]):
        sys.exit("Unsupported observation mode")
    try:
        payload = installed_snapshot(watch=bool(sys.argv[1:]))
    except UnsupportedEngine:
        sys.exit(2)  # Distinct from missing or unreadable inventory.
    except Exception:
        sys.exit("Schedule snapshot unavailable")
    print(json.dumps(payload, allow_nan=False))

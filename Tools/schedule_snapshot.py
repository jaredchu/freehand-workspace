"""Manual, metadata-only snapshot for Workspace. Not a scheduler entry point."""

import json
import os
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


def latest(directory, job_id, now):
    """Only inspect a stable, local 0.5.2 ledger; do not create locks or sidecars."""
    path = directory / "runs.sqlite3"
    before = fingerprint(path)
    uri = path.as_uri() + "?mode=ro&immutable=1"
    with closing(sqlite3.connect(uri, uri=True, timeout=0)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 1024 * 1024)
        db.set_progress_handler(lambda: 1, 200_000)
        if db.execute("SELECT type FROM sqlite_schema WHERE name='runs'").fetchall() != [("table",)]:
            raise ValueError
        row = db.execute("SELECT slot, started_at, finished_at, status FROM runs "
                         "WHERE job_id=? AND trigger='scheduled' ORDER BY started_at DESC, slot DESC LIMIT 1",
                         (job_id,)).fetchone()
    if fingerprint(path) != before:
        raise ValueError
    if row is None:
        return None
    slot, start = recorded(row[0]), recorded(row[1])
    end = recorded(row[2]) if row[2] is not None else None
    status = row[3]
    if (status not in ("running", "failed", "succeeded", "interrupted") or
            (status == "running") != (end is None) or not slot <= start <= (end or now) <= now):
        raise ValueError
    return {"slot": stamp(slot), "started": stamp(start), "finished": stamp(end), "status": status}


def observe(engine, entry, now):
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
    except engine.Drift:
        row["configuration"] = "drift"
        return row
    except (engine.Unavailable, OSError, ValueError):
        return row
    row["configuration"] = "matched"
    # This bridge is for paused migrations. Never inspect an active or ambiguous
    # timer's ledger. Recheck after reading, without acquiring a runner lock.
    if row.get("loaded") is not False or row.get("disabled") is not True:
        return row
    try:
        if entry.kind == "local-timer":
            if slot is not None:
                result = engine.report_outcome(entry, slot)
                if result in ("published", "held", None):
                    row["history"] = result or "noReceipt"
        else:
            attempt = latest(source.state_directory, entry.id, now)
            row.update(latest=attempt, history="recorded" if attempt else "noRecord")
    except (OSError, OverflowError, TypeError, ValueError, sqlite3.Error):
        pass  # Missing, changing or unreadable evidence is not an empty history.
    try:
        if engine.probe(entry) == timer:
            return row
    except (OSError, ValueError):
        pass
    row.pop("latest", None)
    row.update(history="unknown", loaded=None, disabled=None, pathMatches=None)
    return row


def snapshot(engine, now):
    entries = engine.load_registry()
    jobs = [observe(engine, entry, now) for entry in entries]
    if entries != engine.load_registry():
        raise ValueError
    return {"schema": 1, "observed": stamp(now), "jobs": jobs}


def installed_snapshot():
    if version("freehand-scheduler") != "0.5.2":
        raise UnsupportedEngine
    from freehand_scheduler import local_script
    return snapshot(local_script, datetime.now(UTC))


if __name__ == "__main__":
    if len(sys.argv) != 1:
        sys.exit("Snapshot takes no arguments")
    try:
        payload = installed_snapshot()
    except UnsupportedEngine:
        sys.exit(2)  # Distinct from missing or unreadable inventory.
    except Exception:
        sys.exit("Schedule snapshot unavailable")
    print(json.dumps(payload, allow_nan=False))

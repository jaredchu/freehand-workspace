"""Run one already claimed slot through an existing, pinned `local-timer` report command.

The native runner owns the claim, the timeout and the process group. This adapter only
checks that the slot, pins, paused legacy timer and destination still agree, starts the
command from the registered plist once, and looks at report metadata afterwards. It never
changes the registration, opens a report, retries, or prints paths, arguments or output.
"""
from __future__ import annotations

import os
import pwd
import re
import signal
import subprocess
import sys
import threading
from collections.abc import Callable, Mapping
from contextlib import suppress
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path

from . import local_script as ls
from .config import JOB_ID, ZONE_NAME, due_slot

DELIVERED, FAILED, NOT_RUN = 0, 1, 3
MOUNT = Path("/Volumes/NAS")
SLOT = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:00Z")
# The only launchd keys a plist may use. Any other, such as StandardInPath, could change the command
# in a way that is not reproduced here. Output paths, ProcessType and Umask are accepted but not applied.
TOLERATED = {"EnvironmentVariables", "Label", "ProcessType", "ProgramArguments", "RunAtLoad", "StandardErrorPath",
             "StandardOutPath", "StartInterval", "Umask", "WorkingDirectory"}
STOP_GRACE = 3  # Shorter than the native runner's five seconds between TERM and KILL.

# Receives the mount and the pinned argv. Returns True only if the expected volume is mounted there.
VolumeCheck = Callable[[Path, tuple[str, ...]], bool]


class NotRun(Exception):
    """A fixed, printable reason for refusing before launch."""


@dataclass(frozen=True)
class Command:
    argv: tuple[str, ...]
    directory: str
    environment: dict[str, str]


def need(condition: bool, reason: str) -> None:
    if not condition:
        raise NotRun(reason)


def literal(value: object) -> bool:
    return isinstance(value, str) and len(value) <= 4096 and "\x00" not in value


def read_command(plist: dict) -> Command:
    """Take the literal command from a verified plist. Refuse anything that cannot be reproduced."""
    need(plist.keys() <= TOLERATED, "plist uses unsupported launch options")
    argv = plist.get("ProgramArguments")
    need(isinstance(argv, list) and 1 <= len(argv) <= 64 and all(literal(a) for a in argv)
         and os.path.isabs(argv[0]), "plist command is not a bounded absolute command")
    directory = plist.get("WorkingDirectory")
    need(literal(directory) and os.path.isabs(directory), "plist needs an absolute working directory")
    home = pwd.getpwuid(os.getuid()).pw_dir
    declared = plist.get("EnvironmentVariables", {})
    # Dropping an unknown variable could silently change the handler, so refuse it instead.
    need(isinstance(declared, dict) and declared.keys() <= {"PATH", "TZ", "HOME"}
         and declared.get("HOME", home) == home, "plist environment is not supported")
    search = declared.get("PATH", ls.SAFE_PATH)
    need(literal(search) and not ls.CONTROL.search(search)
         and all(part.startswith("/") for part in search.split(":")), "plist PATH is not absolute")
    environment = {"HOME": home, "PATH": search}
    if "TZ" in declared:
        need(literal(declared["TZ"]) and bool(ZONE_NAME.fullmatch(declared["TZ"])), "plist TZ is invalid")
        environment["TZ"] = declared["TZ"]
    return Command(tuple(argv), directory, environment)


def is_due(entry: ls.Entry, slot: datetime, current: datetime) -> bool:
    """The handler reports on the current day, so the slot must be due and on that same local day."""
    return (due_slot(entry.calendar_job(), current, entry.zone, entry.catch_up) == slot
            and current.astimezone(entry.zone).date() == slot.astimezone(entry.zone).date())


def need_paused(entry: ls.Entry) -> None:
    need(ls.classify(ls.probe(entry, reviewed=True)) == "disabled", "legacy timer is not verified as paused")


def destination_ready(entry: ls.Entry, command: Command, volume_ok: VolumeCheck) -> bool:
    """Check the volume before any report metadata, then that the directory is really on it."""
    directory = entry.report_directory
    return (os.path.ismount(MOUNT) and volume_ok(MOUNT, command.argv) is True
            and os.path.realpath(directory) == str(directory)
            and os.stat(directory).st_dev == os.stat(MOUNT).st_dev)


def prepare(job_id: str, pin: str, environ: Mapping[str, str], clock: Callable[[], datetime],
            volume_ok: VolumeCheck | None) -> tuple[ls.Entry, datetime, Command]:
    need(bool(JOB_ID.fullmatch(job_id)) and environ.get("SCHEDULED_JOB") == job_id, "claimed job does not match")
    text = environ.get("SCHEDULED_SLOT", "")
    need(bool(SLOT.fullmatch(text)), "claimed slot is missing or not an exact UTC minute")
    slot = datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)
    entry = ls.find(ls.load_registry(), job_id)
    need(entry is not None and entry.kind == "local-timer", "job is not a registered local timer")
    need(entry.plist_sha256 == pin, "registered plist pin differs from the expected pin")
    try:
        command = read_command(ls.verify_plist(entry))
    except (ls.Drift, ls.Unavailable):
        raise NotRun("registered plist could not be verified") from None
    need(is_due(entry, slot, clock()), "claimed slot is not due now")
    need(MOUNT in entry.report_directory.parents and ".." not in entry.report_directory.parts,
         "report destination is outside the expected volume")
    need(volume_ok is not None, "no volume identity check is configured")
    # Paused before looking, so the legacy timer cannot start a report after the metadata check.
    need_paused(entry)
    need(destination_ready(entry, command, volume_ok), "report volume or destination is not verified")
    need(ls.report_outcome(entry, slot) is None, "a report or claim already exists for this day")
    need_paused(entry)
    return entry, slot, command


def stop(child: subprocess.Popen) -> None:
    """Stop and reap only the direct child. Its group is also ours and belongs to the native runner."""
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    try:
        child.terminate()
        with suppress(subprocess.TimeoutExpired):
            child.wait(timeout=STOP_GRACE)
        if child.returncode is None:
            child.kill()
            child.wait()
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)


def launch(command: Command, due: Callable[[], bool]) -> int | None:
    """Return the exit status, or None if a stop interrupted the running child."""
    child = None
    try:
        with ls.defer_launch_stop():
            need(due(), "claimed slot is no longer due")
            # No new session or group: the native runner's timeout must reach this child too.
            # Reports must be private, so the umask is fixed rather than inherited.
            try:
                child = subprocess.Popen(list(command.argv), cwd=command.directory, env=command.environment,
                                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                         stderr=subprocess.DEVNULL, umask=0o077)
            except (OSError, ValueError):
                raise NotRun("the command could not be started") from None
        return child.wait()
    except KeyboardInterrupt:
        if child is None:
            raise
        return None
    finally:
        if child is not None and child.returncode is None:
            stop(child)


def finish(code: int, message: str) -> int:
    print(f"freehand-scheduler: claimed report {message}", file=sys.stderr)
    return code


def run(job_id: str, registry_plist_sha256: str, *, environ: Mapping[str, str] | None = None,
        now: Callable[[], datetime] | None = None, volume_ok: VolumeCheck | None = None) -> int:
    """Run the claimed slot once: 0 delivered, 1 failed or uncertain, 3 not run.

    `now` is a test seam for this adapter's own checks; the child always uses the real clock.
    Without `volume_ok` nothing runs. Call it from the main thread: SIGTERM, which the native runner
    sends at its timeout, acts as KeyboardInterrupt until this returns. A stop before launch propagates.
    """
    if threading.current_thread() is not threading.main_thread():
        return finish(NOT_RUN, "not run: a stop can only be handled in the main thread")
    active = True

    def interrupt(signum, frame):
        # Only the first TERM interrupts, so a repeated one cannot break into the cleanup.
        nonlocal active
        if active:
            active = False
            raise KeyboardInterrupt

    previous = signal.getsignal(signal.SIGTERM)
    try:
        signal.signal(signal.SIGTERM, interrupt)
        return attempt(job_id, registry_plist_sha256, os.environ if environ is None else environ,
                       now or ls.utcnow, volume_ok)
    finally:
        active = False  # The result is settled. A stop arriving now must not prevent the restore.
        signal.signal(signal.SIGTERM, previous)


def attempt(job_id: str, pin: str, environ: Mapping[str, str], clock: Callable[[], datetime],
            volume_ok: VolumeCheck | None) -> int:
    try:
        entry, slot, command = prepare(job_id, pin, environ, clock, volume_ok)
    except NotRun as exc:
        return finish(NOT_RUN, f"not run: {exc}")
    except Exception:  # Any other text could contain a path or configuration value.
        return finish(NOT_RUN, "not run: verification unavailable")
    try:
        status = launch(command, lambda: is_due(entry, slot, clock()))
    except NotRun as exc:
        return finish(NOT_RUN, f"not run: {exc}")
    except Exception:
        return finish(FAILED, "uncertain: the command could not be observed")
    if status is None:
        return finish(FAILED, "uncertain: interrupted while running")
    if status != 0:
        return finish(FAILED, "failed: the command was unsuccessful")
    try:
        delivered = (destination_ready(entry, command, volume_ok)
                     and ls.report_outcome(entry, slot) == "published")
    except KeyboardInterrupt:
        return finish(FAILED, "uncertain: interrupted before delivery was verified")
    except Exception:
        delivered = False
    if not delivered:
        return finish(FAILED, "uncertain: the command finished but no delivered report was verified")
    return finish(DELIVERED, "delivered")

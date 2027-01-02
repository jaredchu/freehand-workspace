"""Packaged Preview entry point: route one report adapter command, delegate every other command.

Imports stay inside each branch, so an ordinary command never loads the adapter.
"""
from __future__ import annotations

import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

MOUNT = Path("/Volumes/NAS")
DISKUTIL = "/usr/sbin/diskutil"
PROBE_ENV = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
PROBE_TIMEOUT = 5
MAX_PROBE = 256 * 1024
UUID = re.compile(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")


def expected_uuid(mount: Path, argv: tuple[str, ...]) -> str | None:
    """Return the volume pinned by an approved report command, or None for any other shape.

    Indexes count from the interpreter at 0. The adapter pins the plist that supplies
    argv; this checks only the fields needed to identify its volume.
    """
    if not (isinstance(mount, Path) and mount == MOUNT and isinstance(argv, tuple) and len(argv) == 16
            and all(isinstance(value, str) for value in argv)):
        return None
    if not (argv[0].startswith("/") and argv[1:5] == ("-I", "-B", "-S", "-c") and argv[9] == "tick"
            and argv[12] == str(MOUNT) and UUID.fullmatch(argv[13])):
        return None
    return argv[13]


def verified_volume(mount: Path, argv: tuple[str, ...]) -> bool:
    """True only if diskutil reports the pinned volume mounted exactly at the approved path.

    Unsupported commands are refused before the probe. A symlink or unmounted path
    cannot match the reported MountPoint. Success identifies a volume, not a permission.
    """
    expected = expected_uuid(mount, argv)
    if expected is None:
        return False
    try:
        result = subprocess.run([DISKUTIL, "info", "-plist", str(MOUNT)], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=PROBE_TIMEOUT, env=PROBE_ENV)
        if result.returncode != 0 or len(result.stdout) > MAX_PROBE:
            return False
        info = plistlib.loads(result.stdout, fmt=plistlib.FMT_XML)
    except Exception:
        return False  # Missing tool, timeout or malformed reply: the volume is unproven.
    if not isinstance(info, dict):
        return False
    actual = info.get("VolumeUUID")
    return (info.get("MountPoint") == str(MOUNT) and isinstance(actual, str)
            and actual.lower() == expected.lower())


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) == 3 and args[0] == "claimed-report":
        os.umask(0o077)
        from .claimed_report import run
        return run(args[1], args[2], volume_ok=verified_volume)
    from .__main__ import main as scheduler_main
    return scheduler_main(args)

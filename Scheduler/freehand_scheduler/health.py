"""Sample the scheduled Python parent only. Never signal a process or acquire runner.lock."""
from __future__ import annotations

import ctypes
import errno
import os
import sqlite3
import struct
import sys

# Darwin <sys/proc_info.h>: PROC_PIDTBSDINFO, struct proc_bsdinfo. Skip names.
_BSD = struct.Struct("=12I48x6IQQ")
_TABLE = """CREATE TABLE IF NOT EXISTS run_owners (
    job_id TEXT NOT NULL, slot TEXT NOT NULL, trigger TEXT NOT NULL, started_at TEXT NOT NULL,
    device INTEGER NOT NULL, inode INTEGER NOT NULL, pid INTEGER NOT NULL, birth INTEGER NOT NULL,
    PRIMARY KEY(job_id,slot,trigger,started_at)
)"""


def _process(pid: int) -> tuple[int, int] | None:
    if sys.platform != "darwin":
        return None
    query = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_pidinfo
    query.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int)
    buf = ctypes.create_string_buffer(_BSD.size)
    ctypes.set_errno(0)
    n = query(pid, 3, 0, buf, len(buf))
    if n == 0 and ctypes.get_errno() == errno.ESRCH:
        raise ProcessLookupError
    if n != len(buf):
        return None
    fields = _BSD.unpack(buf.raw)
    seconds, micros = fields[-2:]
    if fields[3] != pid or fields[5] != os.geteuid() or not seconds or micros >= 1_000_000:
        return None
    return seconds * 1_000_000 + micros, fields[1]


def register(db: sqlite3.Connection, identity: tuple[str, ...]) -> None:
    """Inside the first optional event transaction, after the runs claim."""
    try:
        pid = os.getpid()
        info = _process(pid)
        path = db.execute("PRAGMA database_list").fetchone()[2]
        if not info or not path:
            return
        file = os.stat(path)
        if not all(-(2**63) <= part < 2**63 for part in (file.st_dev, file.st_ino, info[0])):
            return  # Optional observation must never consume the slot via a bind overflow.
    except (OSError, AttributeError, ValueError, OverflowError, ctypes.ArgumentError):
        return
    db.execute(_TABLE)
    db.execute("INSERT INTO run_owners VALUES(?,?,?,?,?,?,?,?)",
               (*identity, file.st_dev, file.st_ino, pid, info[0]))


def sample(db: sqlite3.Connection, identity: tuple[str, ...], file: tuple[int, int]) -> str | None:
    """Query a stable in-memory image. Return only the coarse state to Watch."""
    try:
        if db.execute("SELECT type FROM sqlite_schema WHERE name='run_owners'").fetchall() != [("table",)]:
            return None
        # A runner may serve many jobs, but the engine serializes attempts per ledger.
        if db.execute("SELECT job_id,slot,trigger,started_at FROM runs WHERE status='running' LIMIT 2").fetchall() != [identity]:
            return None
        owners = db.execute("SELECT device,inode,pid,birth FROM run_owners WHERE job_id=? AND slot=? "
                            "AND trigger=? AND started_at=? LIMIT 2", identity).fetchall()
        if len(owners) != 1 or owners[0][:2] != file:
            return None
        pid, birth = owners[0][2:]
        if type(pid) is not int or not 0 < pid <= 2**31 - 1 or type(birth) is not int or birth <= 0:
            return None
        try:
            current = _process(pid)
        except ProcessLookupError:
            return "gone"
        if current is None:
            return None
        # Darwin <sys/proc.h>: SZOMB, SSTOP, SRUN, SSLEEP.
        if current[0] != birth or current[1] == 5:
            return "gone"
        if current[1] == 4:
            return "suspended"
        if current[1] in (2, 3):
            return "present"
    except (sqlite3.Error, OSError, AttributeError, ValueError, OverflowError, ctypes.ArgumentError):
        pass
    return None

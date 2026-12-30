"""Optional scheduled milestones. The runs row alone owns claims and outcomes."""
from __future__ import annotations

import sqlite3
from datetime import UTC, datetime
from enum import StrEnum

from . import health


class Stage(StrEnum):
    SCRIPT_VERIFIED = "scriptVerified"
    SCRIPT_SPAWNED = "scriptSpawned"
    PROMPT_READ = "promptRead"
    SESSION_CREATED = "sessionCreated"
    PROMPT_SENT = "promptSent"
    FIRST_TOOL = "firstTool"
    FIRST_TEXT = "firstText"


TABLE = """CREATE TABLE IF NOT EXISTS run_events (
    job_id TEXT NOT NULL, slot TEXT NOT NULL, trigger TEXT NOT NULL,
    started_at TEXT NOT NULL, stage TEXT NOT NULL, recorded_at TEXT NOT NULL,
    PRIMARY KEY (job_id, slot, trigger, started_at, stage)
)"""


class Milestones:
    """Only called on the writer thread, outside the claim/session/finish transactions."""

    def __init__(self, db: sqlite3.Connection, key: tuple[str, str, str], started: str):
        self.db = db
        self.identity = (*key, started)
        self.disabled = key[2] != "scheduled"
        self.seen: set[Stage] = set()

    def __call__(self, stage: Stage) -> None:
        if self.disabled or not isinstance(stage, Stage) or stage in self.seen:
            return
        db = self.db
        if db.in_transaction:
            return  # Never commit or roll back somebody else's work.
        when = datetime.now(UTC).isoformat(timespec="microseconds")
        try:
            timeout = db.execute("PRAGMA busy_timeout").fetchone()[0]
            try:
                db.execute("PRAGMA busy_timeout=0")
                with db:
                    db.execute("BEGIN IMMEDIATE")
                    if not self.seen:
                        db.execute(TABLE)
                        health.register(db, self.identity)
                    db.execute("INSERT INTO run_events(job_id, slot, trigger, started_at, stage, recorded_at) "
                               "VALUES(?,?,?,?,?,?)", (*self.identity, stage.value, when))
                self.seen.add(stage)
            finally:
                db.execute(f"PRAGMA busy_timeout={int(timeout)}")
        except sqlite3.Error:
            # A missing milestone must never be a reason to retry a claimed slot.
            self.disabled = True

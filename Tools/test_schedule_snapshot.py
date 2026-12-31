"""Offline projection tests. Python 3.11+ with repository Scheduler sources; no install needed."""

import fcntl
import json
import sqlite3
import sys
import tempfile
import unittest
from contextlib import closing
from datetime import UTC, datetime, timedelta
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import schedule_snapshot as subject

NOW = datetime(2026, 5, 12, 9, tzinfo=UTC)


class Fixture:
    class Drift(Exception):
        pass

    class Unavailable(Exception):
        pass

    def __init__(self, directory):
        self.state_directory = directory
        self.entry = SimpleNamespace(id="mirror", label="alias", kind="script", zone=SimpleNamespace(key="Etc/UTC"),
                                     weekdays=(0, 1), at=NOW.time(), catch_up=timedelta(minutes=10))
        self.observations = []

    def load_registry(self):
        return (self.entry,)

    def probe(self, entry):
        self.observations.append(entry.label)
        return SimpleNamespace(loaded=False, disabled=True, running=False, path_ok=None)

    def verify(self, entry):
        return self

    def last_slot(self, entry, now):
        return now

    def next_slot(self, entry, now):
        return now + timedelta(days=6)


class ProjectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.engine = Fixture(Path(tmp.name))
        self.db = self.engine.state_directory / "runs.sqlite3"

    def row(self):
        return subject.snapshot(self.engine, NOW)["jobs"][0]

    def ledger(self, status="failed"):
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("CREATE TABLE runs(job_id, slot, trigger, started_at, finished_at, status, error, report)")
            for job, trigger, days in [("mirror", "scheduled", 7), ("mirror", "scheduled", 1),
                                       ("mirror", "manual", 0), ("other", "scheduled", 0)]:
                when = (NOW - timedelta(days=days)).isoformat(timespec="microseconds")
                db.execute("INSERT INTO runs VALUES(?,?,?,?,?,?,?,?)", (job, when, trigger, when,
                           None if status == "running" else when, status, "secret-error", "secret-report"))
            db.commit()

    def test_scheduled_history_is_distinct_from_nominal_and_omits_payloads(self):
        self.ledger()
        before = self.db.read_bytes(), self.db.stat().st_mtime_ns
        row = self.row()
        self.assertEqual(row["nominal"] - row["latest"]["slot"], 86400)
        self.assertEqual(row["latest"]["status"], "failed")
        self.assertNotIn("secret", json.dumps(row))
        self.assertEqual(before, (self.db.read_bytes(), self.db.stat().st_mtime_ns))
        self.assertEqual(list(self.db.parent.iterdir()), [self.db])

    def test_previous_only_same_scheduled_job_and_cap(self):
        self.ledger()
        self.assertEqual([r['slot'] for r in self.row()['previous']], [int(NOW.timestamp()) - 7 * 86400])
        with closing(sqlite3.connect(self.db)) as db:
            for days in range(10, 15):
                at = (NOW - timedelta(days=days)).isoformat(timespec="microseconds")
                db.execute('INSERT INTO runs VALUES(?,?,?,?,?,?,?,?)', ('mirror', at, 'scheduled', at, at,
                           'succeeded', 'secret-error', 'secret-report'))
            db.commit()
        self.assertEqual(len(self.row()['previous']), 3)
        self.assertNotIn('secret', json.dumps(self.row()))
        with patch.object(self.engine, 'probe', side_effect=[self.engine.probe(self.engine.entry), OSError()]):
            self.assertNotIn('previous', self.row())

    def test_engine_verifier_and_script_reader_messages(self):
        # Exercise real error producers, without invoking launchd or spawning a script.
        source = Path(__file__).resolve().parents[1] / "Scheduler"
        with patch.object(sys, "path", [str(source), *sys.path]):
            from freehand_scheduler import local_script as engine
        self.assertTrue(Path(engine.__file__).resolve().is_relative_to(source))
        entry = self.engine.entry
        script = self.db.parent.resolve() / "fictional.sh"
        script.write_text("# changed\n")
        job = SimpleNamespace(id=entry.id, script=script, sha256="0" * 64)
        with self.assertRaises(ValueError) as failure:
            engine.read_script(job)
        self.ledger()
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("UPDATE runs SET error=?", (str(failure.exception),))
            db.commit()
        self.assertEqual(self.row()["latest"]["reason"], "scriptPin")
        entry.config = script.with_suffix(".toml")
        entry.config.write_text("# changed\n")
        entry.config.chmod(0o600)
        entry.config_sha256 = "0" * 64
        self.engine.Drift = engine.Drift
        self.engine.verify = lambda item: engine.verify_script(item, {"ProgramArguments": ["script-tick", str(item.config)]})
        self.assertEqual(self.row()["mismatch"], "config")
        self.assertNotIn("latest", self.row())

    def test_repository_scheduler_validation_messages(self):
        source = Path(__file__).resolve().parents[1] / "Scheduler"
        with patch.object(sys, "path", [str(source), *sys.path]):
            from freehand_scheduler import __main__ as cli, agent, evidence, maintenance
        for module in (cli, agent, evidence, maintenance):
            self.assertTrue(Path(module.__file__).resolve().is_relative_to(source))
        self.ledger()
        self.engine.entry.kind = "scheduler"
        root = self.db.parent.resolve()
        project = root / "fixture"
        project.mkdir()
        (root / "config.json").write_text(json.dumps({"projects": {str(project): "trusted"}}))
        config = SimpleNamespace(path=root / "sample.toml")
        config.path.write_text("# sample")
        config.path.chmod(0o600)
        spec = SimpleNamespace(helper="secret.py", sha256="0" * 64)
        helper = root / spec.helper
        helper.write_text("# not executed")
        helper.chmod(0o600)
        native = SimpleNamespace(id="mirror", mode="native", prompt_sha256="0" * 64)
        reader = SimpleNamespace(id="mirror", mode="agent", read_files=["secret.md"], skills=[])
        for reason, check, args in [
            ("promptPin", cli.decode_prompt, (b"secret", native)),
            ("helperPin", evidence.verified_source, (config, spec, project)),
            ("missingSource", agent.documents, (reader, project, root)),
            ("cursor", maintenance._context_cursor, ([], "secret.md")),
        ]:
            with self.subTest(reason=reason):
                with self.assertRaises(ValueError) as failure:
                    check(*args)
                with closing(sqlite3.connect(self.db)) as db:
                    db.execute("UPDATE runs SET error=?", (str(failure.exception),))
                    db.commit()
                row = self.row()
                self.assertEqual(row["latest"].get("reason"), reason)
                self.assertNotIn("secret", json.dumps(row))

    def test_pin_mismatch_is_specific_without_allowing_history(self):
        for message, pin in (("plist digest differs from registry", "plist"),
                             ("config digest differs from registry", "config"),
                             ("script digest differs from its pin", "script"),
                             ("config digest differs from registry: secret", None)):
            with patch.object(self.engine, "verify", side_effect=Fixture.Drift(message)), \
                    patch.object(subject, "latest", side_effect=AssertionError):
                row = self.row()
                self.assertEqual(row.get("mismatch"), pin)
                self.assertEqual(row["history"], "unknown")
                self.assertNotIn("secret", json.dumps(row))

    def test_exit_is_bound_to_latest_scheduled_failure_in_both_modes(self):
        self.ledger()
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("ALTER TABLE runs ADD COLUMN session_id")
            db.execute("UPDATE runs SET error='Exit status 79'")
            db.execute("UPDATE runs SET error='Exit status 70' WHERE job_id='mirror' AND trigger='scheduled' "
                       "AND started_at=(SELECT max(started_at) FROM runs WHERE trigger='scheduled' AND job_id='mirror')")
            db.commit()
            for read in [self.row, self.sample] if hasattr(sqlite3.Connection, "deserialize") else [self.row]:
                row = read()
                self.assertEqual(row["latest"]["exitCode"], 70)
                self.assertNotIn("exitCode", row["previous"][0])
                self.assertNotIn("secret", json.dumps(row))
            db.execute("UPDATE runs SET status='succeeded'")
            db.commit()
            self.assertNotIn("exitCode", self.row()["latest"])

    def test_only_bounded_categories_leave_the_reader(self):
        self.ledger()
        with closing(sqlite3.connect(self.db)) as db:
            for kind, text, reason in [
                ("scheduler", "mirror: missing read source: done/secret.md", "missingSource"),
                ("scheduler", "Invalid input: secret", "invalidInput"),
                ("scheduler", "secret.md must contain exactly one 'Latest reviewed cursor **N**'", "cursor"),
                ("scheduler", "Evidence helper does not match the approved SHA-256", "helperPin"),
                ("scheduler", "mirror: native prompt does not match approved SHA-256", "promptPin"),
                ("script", "mirror: script does not match approved SHA-256", "scriptPin"),
                ("script", "Timed out; process group stopped", "timeout"),
                ("script", "Grace window ended before launch", "late"),
                ("scheduler", "other: missing read source: secret.md", None),
                ("scheduler", "Exit status 79", None), ("script", "Invalid input: secret", None),
                ("scheduler", "mirror: missing read source: " + "secret" * 200, None),
                ("script", "Exit status 70\nsecret", None), ("script", "Exit status 256", None),
                ("script", "Exit status -9", None),
                ("script", b"Exit status 70", None), ("script", "Exit status 0", None),
            ]:
                self.engine.entry.kind = kind
                db.execute("UPDATE runs SET error=?", (text,))
                db.commit()
                row = self.row()
                self.assertEqual(row["latest"].get("reason"), reason)
                self.assertNotIn("reason", row["previous"][0])
                self.assertNotIn("exitCode", json.dumps(row))
                self.assertNotIn("secret", json.dumps(row))
            db.execute("ALTER TABLE runs RENAME COLUMN error TO old_error")
            db.commit()
            self.assertEqual(self.row()["latest"]["status"], "failed")

    def test_probe_uses_registered_alias_even_if_drifted(self):
        with patch.object(self.engine, "verify", side_effect=Fixture.Drift("private-path")), \
                patch.object(subject, "latest", side_effect=AssertionError):
            row = self.row()
        self.assertEqual(self.engine.observations, ["alias"])
        self.assertEqual((row["id"], row["configuration"], row["disabled"], row["loaded"]),
                         ("mirror", "drift", True, False))
        self.assertNotIn("private-path", json.dumps(row))
        self.assertNotIn("alias", json.dumps(row))

    def test_unknown_database_text_and_missing_ledger_are_not_outcomes(self):
        self.assertEqual(self.row()["history"], "unknown")
        self.assertFalse(self.db.exists())
        self.ledger("private-status")
        row = self.row()
        self.assertEqual(row["history"], "unknown")
        self.assertNotIn("private-status", json.dumps(row))

    def test_unstable_or_linked_database_is_not_used(self):
        self.ledger()
        with patch.object(subject, "fingerprint", side_effect=[1, 2]):
            self.assertEqual(self.row()["history"], "unknown")
        for suffix in ("-wal", "-shm", "-journal"):
            marker = self.db.with_name(self.db.name + suffix)
            marker.touch()
            self.assertEqual(self.row()["history"], "unknown")
            marker.unlink()
        self.db.rename(self.db.parent / "real")
        self.db.symlink_to("real")
        self.assertEqual(self.row()["history"], "unknown")

    def test_timer_metadata_cannot_create_an_attempt(self):
        self.engine.entry.kind = "local-timer"
        with patch.object(self.engine, "report_outcome", create=True, return_value="published"):
            row = self.row()
        self.assertNotIn("latest", row)
        self.assertEqual(row["history"], "published")

    def test_missing_probe_preserves_configuration_without_guessing_state(self):
        with patch.object(self.engine, "probe", side_effect=OSError):
            row = self.row()
        self.assertNotIn("loaded", row)
        self.assertEqual(row["configuration"], "matched")

    def test_missing_receipt_directory_keeps_timer_observation(self):
        self.engine.entry.kind = "local-timer"
        with patch.object(self.engine, "report_outcome", create=True, side_effect=OSError):
            row = self.row()
        self.assertEqual(row["history"], "unknown")
        self.assertTrue(row["disabled"])

    def test_version_or_registry_change_stops_capture(self):
        with patch.object(subject, "version", return_value="0.5.1"), self.assertRaises(subject.UnsupportedEngine):
            subject.installed_snapshot()
        with patch.object(self.engine, "load_registry", side_effect=[(), (self.engine.entry,)]), self.assertRaises(ValueError):
            self.row()

    def test_active_or_ambiguous_timers_do_not_open_history(self):
        for loaded, disabled in [(True, False), (True, True), (False, None), (None, True), (False, False)]:
            state = SimpleNamespace(loaded=loaded, disabled=disabled, path_ok=None)
            with patch.object(self.engine, "probe", return_value=state), \
                    patch.object(subject, "latest", side_effect=AssertionError):
                self.assertEqual(self.row()["history"], "unknown")

    def test_discard_history_after_status_change(self):
        self.ledger()
        paused = self.engine.probe(self.engine.entry)
        for second in [OSError(), SimpleNamespace(loaded=True, disabled=False, path_ok=True)]:
            with patch.object(self.engine, "probe", side_effect=[paused, second]):
                row = self.row()
                self.assertNotIn("latest", row)
                self.assertIsNone(row["loaded"])
                self.assertEqual(row["history"], "unknown")

    def test_running_record_and_unavailable_verification(self):
        self.ledger("running")
        self.assertEqual(self.row()["latest"]["status"], "running")
        with patch.object(self.engine, "verify", side_effect=Fixture.Unavailable), \
                patch.object(subject, "latest", side_effect=AssertionError):
            self.assertEqual(self.row()["configuration"], "unknown")


    def prepare_watch(self):
        self.ledger("running")
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("ALTER TABLE runs ADD COLUMN session_id")
        self.engine.probe = lambda entry: SimpleNamespace(loaded=True, disabled=False, path_ok=True)

    def sample(self):
        return subject.snapshot(self.engine, NOW, watch=True)["jobs"][0]

    @unittest.skipUnless(hasattr(sqlite3.Connection, "deserialize"), "no memory image support")
    def test_only_watch_open_verified_attempts_can_receive_coarse_runner_state(self):
        self.prepare_watch()
        when = (NOW - timedelta(days=1)).isoformat(timespec="microseconds")
        queries = []

        def probe(db, identity, file):
            self.assertEqual(db.execute('PRAGMA database_list').fetchone()[2], '')
            self.assertEqual(identity, ('mirror', when, 'scheduled', when))
            self.assertEqual(file, (self.db.stat().st_dev, self.db.stat().st_ino))
            queries.append(identity)
            return 'present' if len(queries) == 1 else 'secret-runner-id'

        def watched():
            return subject.snapshot(self.engine, NOW, watch=True, probe_runner=probe)['jobs'][0]['latest']

        self.assertNotIn('runner', watched())
        self.assertFalse(queries)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute('CREATE TABLE run_events(job_id, slot, trigger, started_at, stage, recorded_at)')
            db.execute("INSERT INTO run_events VALUES('mirror',?,'scheduled',?,'scriptVerified',?)", (when, when, when))
            db.commit()
            self.assertNotIn('runner', self.sample()['latest'])
            self.assertEqual(watched()['runner'], 'present')
            self.assertNotIn('runner', watched())
            db.execute("UPDATE runs SET status='failed', finished_at=started_at")
            db.commit()
            self.assertNotIn('runner', watched())
            self.assertEqual(len(queries), 2)

    @unittest.skipUnless(hasattr(sqlite3.Connection, "deserialize"), "no memory image support")
    def test_watch_events_are_optional_and_match_one_scheduled_attempt(self):
        self.ledger()
        when = (NOW - timedelta(days=1)).isoformat(timespec="microseconds")
        def watch():
            return subject.snapshot(self.engine, NOW, watch=True)["jobs"][0]["latest"]
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("ALTER TABLE runs ADD COLUMN session_id")
            self.assertNotIn("events", watch())
            db.execute("CREATE TABLE run_events(job_id, slot, trigger, started_at, stage, recorded_at)")
            for job, slot, trigger, start in [("mirror", when, "manual", when), ("other", when, "scheduled", when),
                                              ("mirror", when, "scheduled", "other"), ("mirror", "old", "scheduled", when)]:
                db.execute("INSERT INTO run_events VALUES(?,?,?,?,?,?)", (job, slot, trigger, start, "secret", when))
            for stage in ["scriptVerified", "scriptSpawned"]:
                db.execute("INSERT INTO run_events VALUES('mirror',?,'scheduled',?,?,?)", (when, when, stage, when))
            db.commit()
            self.assertEqual([event["stage"] for event in watch()["events"]], ["scriptVerified", "scriptSpawned"])
            self.assertNotIn("events", self.row()["latest"])
            for stage, at in [("secret", when), ("scriptSpawned", when), ("scriptVerified", "invalid"),
                              ("scriptVerified", NOW.isoformat(timespec="microseconds"))]:
                db.execute("UPDATE run_events SET stage=?, recorded_at=? WHERE rowid=5",
                           (stage, at))
                db.commit()
                self.assertNotIn("events", watch())
                self.assertEqual(watch()["status"], "failed")

    @unittest.skipUnless(hasattr(sqlite3.Connection, "deserialize"), "no memory image support")
    def test_event_after_cutoff_does_not_hide_earlier_stage(self):
        self.prepare_watch()
        when = (NOW - timedelta(days=1)).isoformat(timespec="microseconds")
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("CREATE TABLE run_events(job_id, slot, trigger, started_at, stage, recorded_at)")
            for stage, offset in [("scriptVerified", -1), ("scriptSpawned", 1)]:
                at = (NOW + timedelta(microseconds=offset)).isoformat(timespec="microseconds")
                db.execute("INSERT INTO run_events VALUES('mirror',?,'scheduled',?,?,?)", (when, when, stage, at))
            db.commit()
        self.assertEqual([e["stage"] for e in self.sample()["latest"]["events"]], ["scriptVerified"])
        later = subject.snapshot(self.engine, NOW + timedelta(seconds=1), watch=True)["jobs"][0]
        self.assertEqual([e["stage"] for e in later["latest"]["events"]], ["scriptVerified", "scriptSpawned"])

    @unittest.skipUnless(hasattr(sqlite3.Connection, "deserialize"), "no memory image support")
    def test_watch_script_and_agent_do_not_lock_runner_or_publish_session_ids(self):
        self.prepare_watch()
        self.assertEqual(self.row()["history"], "unknown")  # manual mode still skips active
        with (self.db.parent / "runner.lock").open("a") as lock, closing(sqlite3.connect(self.db, timeout=0)) as db:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            db.execute("BEGIN EXCLUSIVE")
            with patch.object(sqlite3, "connect", wraps=sqlite3.connect) as connect:
                self.assertEqual(self.sample()["latest"]["status"], "running")
                self.assertEqual(connect.call_args.args[0], ":memory:")
            db.execute("UPDATE runs SET session_id='secret-id'")
            self.assertEqual(self.sample()["history"], "unknown")  # rollback journal
            db.commit()
            self.assertNotIn("sessionRecorded", self.sample()["latest"])
            self.engine.entry.kind = "scheduler"
            sample = self.sample()
            self.assertTrue(sample["latest"]["sessionRecorded"])
            self.assertNotIn("secret", json.dumps(sample))
            db.execute("UPDATE runs SET status='interrupted', finished_at=started_at")
            db.commit()
            self.assertEqual(self.sample()["latest"]["status"], "interrupted")

    @unittest.skipUnless(hasattr(sqlite3.Connection, "deserialize"), "no memory image support")
    def test_watch_keeps_registration_and_rechecks_new_milestones_next_sample(self):
        self.prepare_watch()
        start, end = self.engine.probe(self.engine.entry), self.engine.probe(None)
        start.running, end.running = True, False
        with patch.object(self.engine, "probe", side_effect=[start, end]):
            row = self.sample()
            self.assertTrue(row["loaded"])
            self.assertEqual(row["latest"]["status"], "running")
        later = NOW + timedelta(microseconds=1)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("UPDATE runs SET status='succeeded', finished_at=?", (later.isoformat(),))
            db.commit()
        self.assertEqual(self.sample()["history"], "unknown")
        next_row = subject.snapshot(self.engine, later, watch=True)["jobs"][0]
        self.assertEqual(next_row["latest"]["status"], "succeeded")

    def test_watch_rejects_oversized_wal_or_changing_image(self):
        self.prepare_watch()
        original = self.db.read_bytes()
        with self.db.open("r+b") as file:
            file.truncate(16 * 1024 * 1024 + 1)
        self.assertEqual(self.sample()["history"], "unknown")
        self.db.write_bytes(original[:18] + bytes([2, 2]) + original[20:])
        self.assertEqual(self.sample()["history"], "unknown")
        self.db.write_bytes(original)
        stamp = subject.fingerprint(self.db)
        with patch.object(subject, "fingerprint", side_effect=[stamp, stamp, None]):
            self.assertEqual(self.sample()["history"], "unknown")

    def test_watch_skips_ambiguous_or_changed_registration(self):
        self.prepare_watch()
        first = self.engine.probe(self.engine.entry)
        wrong = SimpleNamespace(loaded=True, disabled=False, path_ok=False)
        with patch.object(self.engine, "probe", return_value=wrong), patch.object(subject, "latest", side_effect=AssertionError):
            self.assertEqual(self.sample()["history"], "unknown")
        with patch.object(self.engine, "probe", side_effect=[first, wrong]):
            self.assertIsNone(self.sample()["loaded"])


def transfer_fixture():
    """Optional Python-to-Swift fixture. Only temporary, fictional data."""
    case = ProjectionTests()
    case.setUp()
    try:
        case.ledger("running")
        engine = case.engine
        rows = [case.row()]
        for name, matches in (("enabled", True), ("mismatch", False), ("unverified", None)):
            engine.entry.id = name
            state = SimpleNamespace(loaded=True, disabled=False, path_ok=matches)
            with patch.object(engine, "probe", return_value=state):
                rows.append(case.row())
        engine.entry.id = "missing"
        with patch.object(engine, "verify", side_effect=Fixture.Unavailable):
            rows.append(case.row())
        engine.entry.id = "mirror"
        with closing(sqlite3.connect(case.db)) as db:
            db.execute("UPDATE runs SET status='failed', finished_at=started_at, error='Exit status 79'")
            db.commit()
        rows.append(dict(case.row(), id="failed-script"))
        engine.entry.kind = "scheduler"
        with closing(sqlite3.connect(case.db)) as db:
            db.execute("UPDATE runs SET error='mirror: missing read source: secret.md'")
            db.commit()
        rows.append(dict(case.row(), id="failed-agent"))
        engine.entry.id = "drift"
        with patch.object(engine, "verify", side_effect=Fixture.Drift("config digest differs from registry")):
            rows.append(case.row())
        engine.entry.id = "draft"
        engine.entry.kind = "draft"
        engine.entry.catch_up = timedelta(0)
        rows.append(case.row())
        return {"schema": 1, "observed": int(NOW.timestamp()), "jobs": rows}
    finally:
        case.doCleanups()


if __name__ == "__main__":
    print(json.dumps(transfer_fixture()))

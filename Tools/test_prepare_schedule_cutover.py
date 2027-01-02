"""Offline cutover catalog tests: real engine validation over a fictional home and a fake launchctl."""

import contextlib
import hashlib
import io
import json
import plistlib
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import prepare_schedule_cutover as subject

engine = subject.repository_engine()
SECRET = "fictional-secret"
MODEL = "fictional-model"
DAYS = ["mon", "wed"]
TIMEOUTS = {"native": 900, "agent": 300, "workspace": 600, "report": 120, "script": 7200}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def toml(fields):
    return "".join(f"{key} = {json.dumps(value)}\n" for key, value in fields.items())


class CatalogTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.home, True)
        self.folder(".config")
        self.registry = self.folder(".config/freehand-scheduler") / "registry.toml"
        self.folder("Library")
        self.agents = self.folder("Library/LaunchAgents")
        self.out = self.folder("review")
        self.entries, self.labels, self.loaded, self.calls = [], [], set(), []
        refuse = mock.Mock(side_effect=AssertionError("no process may start"))
        for patch in (mock.patch("pathlib.Path.home", return_value=self.home),
                      mock.patch.object(engine, "launchctl", self.launchctl),
                      mock.patch("subprocess.run", refuse), mock.patch("subprocess.Popen", refuse),
                      mock.patch("shutil.which", return_value=None)):
            patch.start()
            self.addCleanup(patch.stop)

    def folder(self, name):
        path = self.home / name
        path.mkdir(parents=True, exist_ok=True)
        path.chmod(0o700)
        return path

    def write(self, path, data, mode=0o600):
        path.write_bytes(data if isinstance(data, bytes) else data.encode())
        path.chmod(mode)
        return path

    def launchctl(self, *args):
        """Answer the two read-only queries. Any other verb would be an activation or a change."""
        self.calls.append(args)
        if args[0] == "print":
            label = args[1].rsplit("/", 1)[1]
            if label not in self.loaded:
                return engine.NOT_FOUND, ""
            return 0, (f"{args[1]} = {{\n\tactive count = 0\n\tpath = {self.agents / (label + '.plist')}\n"
                       "\ttype = LaunchAgent\n\tstate = not running\n}\n")
        if args == ("print-disabled", engine.domain()):
            states = [(label, "enabled" if label in self.loaded else "disabled") for label in self.labels]
            return 0, "disabled services = {\n" + "".join(f'\t"{k}" => {v}\n' for k, v in states) + "}\n"
        raise AssertionError("launchd change attempted")

    def enroll(self, ident, mode, suffix=None):
        """Enroll one fictional timer and return its config path, if its kind has one."""
        kind = mode if mode in ("script", "local-timer", "draft") else "scheduler"
        days = list(engine.WEEKDAYS) if kind == "local-timer" else DAYS
        calendar = {"timezone": "Etc/UTC", "weekdays": days, "at": "09:00"}
        entry = {"id": ident, "kind": kind, **calendar}
        label = engine.LABEL_PREFIX + (suffix or ident)
        config, tail = None, ["fictional-command"]
        if kind in ("script", "scheduler"):
            folder = self.folder(f"jobs/{ident}")
            config = folder / "job.toml"
        if kind == "script":
            script = self.write(folder / "job.sh", f"echo {SECRET}\n", 0o700)
            self.write(config, toml({"id": ident, "enabled": True, "allow_script": True, "script": str(script),
                                     "arguments": [SECRET], "sha256": digest(script), **calendar,
                                     "grace_minutes": 10, "timeout_seconds": TIMEOUTS[mode]}))
            tail = ["script-tick", str(config)]
        elif kind == "scheduler":
            prompt = self.write(folder / "prompt.md", f"Use {SECRET}\n")
            job = {"id": ident, "at": "09:00", "weekdays": days, "enabled": True, "mode": mode,
                   "prompt_file": "prompt.md", "timeout_seconds": TIMEOUTS[mode]}
            if mode == "agent":
                job.update(read_files=["notes.md"], write_files=["report.md"], memory=True)
            elif mode != "report":
                job.update(working_directory=str(folder), model=MODEL, effort="high")
            actions = ""
            if mode == "native":
                job.update(allow_user_commands=True, prompt_sha256=digest(prompt))
            elif mode == "workspace":
                job["skills"] = ["fictional-skill"]
                actions = "[[jobs.actions]]\n" + toml({"skill": "fictional-skill", "helper": "act.py",
                                                       "sha256": "0" * 64, "max_age_seconds": 60,
                                                       "timeout_seconds": 10})
            self.write(config, toml({"timezone": "Etc/UTC", "catch_up_minutes": 10})
                       + "[[jobs]]\n" + toml(job) + actions)
            tail = ["--config", str(config), "launchd-tick"]
        if kind != "draft":
            plist = self.write(self.agents / f"{label}.plist", plistlib.dumps({
                "Label": label, "StartInterval": 60, "RunAtLoad": True,
                "ProgramArguments": ["/fictional/python3", *tail]}), 0o644)
            entry.update(catch_up_minutes=10, plist_sha256=digest(plist))
            self.labels.append(label)
        if config:
            entry.update(config=str(config), config_sha256=digest(config))
        if kind == "local-timer":
            entry["report_directory"] = "/fictional/unmounted/reports"
        if suffix:
            entry["label_suffix"] = suffix
        self.entries.append(entry)
        self.save()
        return config

    def save(self):
        self.write(self.registry, "\n".join("[[timers]]\n" + toml(entry) for entry in self.entries))

    def enroll_all(self):
        self.enroll("native-job", "native", "user")
        for ident, mode in (("agent-job", "agent"), ("workspace-job", "workspace"), ("report-job", "report"),
                            ("script-job", "script"), ("external-job", "local-timer"), ("draft-job", "draft")):
            self.enroll(ident, mode)

    def rows(self, holds=None):
        return {row["id"]: row for row in subject.build(engine, holds)["rows"]}

    def files(self):
        return {path: (path.read_bytes(), path.stat().st_mtime_ns)
                for path in self.home.rglob("*") if path.is_file()}

    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = subject.main([str(arg) for arg in argv], engine)
        return code, out.getvalue(), err.getvalue()

    def test_every_kind_keeps_one_disabled_row_without_writes_or_activation(self):
        self.enroll_all()
        before = self.files()
        catalog = subject.build(engine)
        self.assertEqual([row["id"] for row in catalog["rows"]], [entry["id"] for entry in self.entries])
        self.assertEqual(catalog, subject.build(engine))  # Reproducible, including migration ids.
        self.assertEqual(len({row["migrationId"] for row in catalog["rows"]}), 7)
        self.assertEqual(before, self.files())
        self.assertEqual({call[0] for call in self.calls}, {"print", "print-disabled"})
        rows = {row["id"]: row for row in catalog["rows"]}
        for ident, mode, timeout, blockers in (
                ("native-job", "native-agent", 900, []),
                ("agent-job", "document-agent", 300, [subject.INPUTS]),
                ("workspace-job", "workspace-actions", 600, [subject.INPUTS]),
                ("report-job", "prompt-report", 120, [subject.INPUTS]),
                ("script-job", "local-bash", 7200, []),
                ("external-job", "external-report", None, ["native report adapter not ready"]),
                ("draft-job", "draft", None, ["draft was never installed"])):
            with self.subTest(ident):
                row = rows[ident]
                self.assertIs(row["disabled"], True)
                self.assertEqual((row["mode"], row["timeoutSeconds"], row["blockers"]), (mode, timeout, blockers))
                self.assertEqual(row["ownerApproval"], "not recorded")
                self.assertEqual(row["graceMinutes"], None if mode == "draft" else 10)
                self.assertEqual(row["cadence"], {"at": "09:00", "timezone": "Etc/UTC", "weekdays":
                                 list(engine.WEEKDAYS) if mode == "external-report" else DAYS})
        text = json.dumps(catalog)
        for hidden in (SECRET, MODEL, "/fictional/", "launchd-tick", "job.sh", "prompt.md"):
            self.assertNotIn(hidden, text)

    def test_alias_pins_and_declarations_are_carried_exactly(self):
        config = self.enroll("native-job", "native", "user")
        script = self.enroll("script-job", "script", "nightly")
        self.enroll("agent-job", "agent")
        rows = self.rows()
        native = rows["native-job"]
        self.assertEqual((native["label"], native["config"]), ("io.freehand-scheduler.user", str(config)))
        self.assertEqual(native["pins"], {"plist": self.entries[0]["plist_sha256"], "config": digest(config),
                                          "prompt": digest(config.with_name("prompt.md"))})
        self.assertEqual(rows["script-job"]["label"], "io.freehand-scheduler.nightly")
        self.assertEqual(rows["script-job"]["pins"]["script"], digest(script.with_name("job.sh")))
        self.assertEqual(rows["script-job"]["declaredAuthorization"], {"enabled": True, "commands": True})
        self.assertEqual(rows["agent-job"]["declaredAuthorization"],
                         {"enabled": True, "commands": False, "memory": True, "writeFiles": 1,
                          "maintenance": False, "actions": 0})
        # The stable id follows the registry id, not the alias or its pins.
        self.entries.clear()
        self.enroll("native-job", "native")
        self.assertEqual(self.rows()["native-job"]["migrationId"], native["migrationId"])

    def test_active_and_unknown_timers_are_blocked_separately_from_matched_sources(self):
        self.enroll("script-job", "script", "nightly")
        self.loaded.add("io.freehand-scheduler.nightly")
        row = self.rows()["script-job"]
        self.assertEqual((row["timer"], row["source"]["state"]), ("active", "matched"))
        self.assertEqual(row["blockers"], ["old timer still active"])
        with mock.patch.object(engine, "launchctl", lambda *args: (1, "")):
            self.assertEqual(self.rows()["script-job"]["blockers"], ["old timer state unknown"])
        self.loaded.clear()
        self.labels.clear()  # Unloaded, but without the disabled override.
        self.assertEqual(self.rows()["script-job"]["blockers"], ["old timer state inconsistent"])

    def test_drifted_and_missing_sources_keep_their_rows(self):
        self.enroll_all()
        jobs = self.home / "jobs"
        self.write(jobs / "script-job/job.sh", "echo changed\n", 0o700)
        self.write(jobs / "native-job/prompt.md", "changed\n")
        (jobs / "agent-job/job.toml").unlink()
        with (jobs / "report-job/job.toml").open("a") as config:
            config.write("# changed\n")
        self.write(self.agents / "io.freehand-scheduler.draft-job.plist", b"fictional")
        rows = self.rows()
        self.assertEqual(len(rows), 7)
        for ident, state, detail in (
                ("script-job", "drift", "script digest differs from its pin"),
                ("native-job", "drift", "native prompt digest differs from its pin"),
                ("agent-job", "unavailable", "Scheduler config is missing"),
                ("report-job", "drift", "config digest differs from registry"),
                ("draft-job", "drift", "a plist exists for a draft entry")):
            with self.subTest(ident):
                row = rows[ident]
                self.assertEqual(row["source"], {"state": state, "detail": detail})
                self.assertIn(subject.SOURCE_BLOCKERS[state], row["blockers"])
                self.assertIs(row["disabled"], True)
                self.assertIsNone(row["timeoutSeconds"])
                self.assertIsNone(row["declaredAuthorization"])
        self.assertEqual(rows["native-job"]["mode"], "unverified")
        self.assertEqual(rows["native-job"]["pins"].keys(), {"plist", "config"})

    def test_config_for_another_job_is_drift(self):
        config = self.enroll("report-job", "report")
        self.write(config, config.read_text().replace("report-job", "other-job"))
        self.entries[0]["config_sha256"] = digest(config)
        self.save()
        self.assertEqual(self.rows()["report-job"]["source"],
                         {"state": "drift", "detail": "config must contain exactly the registered job"})

    def test_changes_during_inspection_are_held_or_refused(self):
        self.enroll("script-job", "script")
        verified = engine.verify(engine.load_registry()[0])
        with mock.patch.object(engine, "verify", side_effect=[verified, engine.Drift("fictional")]):
            row = self.rows()["script-job"]
        self.assertEqual((row["source"]["state"], row["blockers"]), ("changed", ["source changed during inspection"]))
        entries = engine.load_registry()
        self.enroll("draft-job", "draft")
        with mock.patch.object(engine, "load_registry", side_effect=[entries, engine.load_registry()]), \
                self.assertRaisesRegex(ValueError, "changed during inspection"):
            subject.build(engine)

    def test_holds_are_explicit_and_absence_is_not_approval(self):
        self.enroll("native-job", "native")
        self.enroll("script-job", "script")
        rows = self.rows({"native-job": "Waiting for a fictional review"})
        self.assertEqual(rows["native-job"]["ownerHold"], "Waiting for a fictional review")
        self.assertEqual(rows["native-job"]["blockers"], ["owner hold"])
        self.assertEqual((rows["script-job"]["ownerHold"], rows["script-job"]["ownerApproval"]),
                         (None, "not recorded"))
        self.assertFalse(subject.build(engine)["holdsSupplied"])
        self.assertTrue(subject.build(engine, {})["holdsSupplied"])
        for holds in ({"missing-job": "x"}, {"native-job": " "}, {"native-job": None}, {"native-job": "a\nb"}, []):
            with self.subTest(holds), self.assertRaises(ValueError):
                subject.build(engine, holds)

    def test_bad_registry_identity_refuses_the_whole_set(self):
        with self.assertRaisesRegex(ValueError, r"Registry unavailable \(FileNotFoundError\)"):
            subject.build(engine)
        self.save()
        with self.assertRaisesRegex(ValueError, "no timers"):
            subject.build(engine)
        self.enroll("script-job", "script")
        entry, = engine.load_registry()
        with mock.patch.object(engine, "load_registry", return_value=(entry, entry)), \
                self.assertRaisesRegex(ValueError, "duplicate"):
            subject.build(engine)
        for change in ({"id": "other-job", "label_suffix": "script-job"}, {"id": "Bad_Id"}, {"at": "9:00"}):
            self.entries[1:] = [{**self.entries[0], **change}]
            self.save()
            with self.subTest(change):
                code, out, err = self.run_cli("--output", self.out / "catalog.json")
                self.assertEqual((code, out), (1, ""))
                self.assertNotIn(str(self.home), err)
        self.assertEqual(list(self.out.iterdir()), [])

    def test_cli_creates_one_private_file_and_never_replaces(self):
        self.enroll_all()
        holds = self.write(self.out / "holds.json", json.dumps({"script-job": "Fictional reason"}))
        target = self.out / "catalog.json"
        code, out, err = self.run_cli("--output", target, "--holds", holds)
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(out, "Wrote a private review catalog: 7 disabled rows, 6 blocked\n")
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(target.read_text()), subject.build(engine, {"script-job": "Fictional reason"}))
        before = target.read_bytes()
        link = self.out / "link.json"
        link.symlink_to(self.out / "elsewhere.json")
        for path in (target, link, Path("relative.json"), self.out / "missing" / "x.json",
                     subject.ROOT / "private-catalog.json"):
            with self.subTest(path):
                code, out, err = self.run_cli("--output", path)
                self.assertEqual((code, out), (1, ""))
                self.assertNotIn(str(self.home), err)
        self.assertEqual(target.read_bytes(), before)
        self.assertFalse((self.out / "elsewhere.json").exists())
        self.assertFalse((subject.ROOT / "private-catalog.json").exists())

    def test_cli_removes_its_own_partial_file(self):
        self.enroll("script-job", "script")
        with mock.patch.object(subject.os, "fsync", side_effect=OSError("fictional")):
            self.assertEqual(self.run_cli("--output", self.out / "catalog.json")[0], 1)
        self.assertEqual(list(self.out.iterdir()), [])

    def test_summary_is_redacted_and_holds_must_be_private(self):
        self.enroll_all()
        holds = self.write(self.out / "holds.json", json.dumps({"script-job": SECRET}))
        code, out, _ = self.run_cli("--summary", "--holds", holds)
        self.assertEqual(code, 0)
        counts = json.loads(out)
        self.assertEqual((counts["rows"], counts["disabled"], counts["blocked"]), (7, 7, 6))
        self.assertEqual(counts["blockers"]["owner hold"], 1)
        for hidden in (SECRET, MODEL, str(self.home), engine.LABEL_PREFIX,
                       *(entry["id"] for entry in self.entries)):
            self.assertNotIn(hidden, out)
        catalog = subject.build(engine)
        catalog["rows"][0]["blockers"] = [SECRET]
        with self.assertRaises(ValueError):
            subject.summary(catalog)
        catalog["rows"][0].update(blockers=[], disabled=False)
        with self.assertRaises(ValueError):
            subject.summary(catalog)
        holds.chmod(0o644)
        self.assertEqual(self.run_cli("--summary", "--holds", holds)[:2], (1, ""))
        self.write(holds, '{"script-job": "a", "script-job": "b"}')
        self.assertEqual(self.run_cli("--summary", "--holds", holds)[:2], (1, ""))


if __name__ == "__main__":
    unittest.main()

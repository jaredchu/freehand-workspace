"""Offline cutover catalog tests: real engine validation over a fictional home and a fake launchctl."""

import contextlib
import dataclasses
import hashlib
import io
import json
import os
import plistlib
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import prepare_schedule_cutover as subject

engine = subject.repository_engine()
from freehand_scheduler import __main__ as runner, claimed_report, workspace_dispatch  # noqa: E402  This checkout's.

VOLUME_ID = "01234567-89AB-CDEF-0123-456789ABCDEF"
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
        refuse = self.refuse = mock.Mock(side_effect=AssertionError("no process may start"))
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

    def repin(self, config=None, **plist):
        """Register the current bytes of the last enrolled timer, like a reviewed registry edit."""
        path = self.agents / f"{self.labels[-1]}.plist"
        self.write(path, plistlib.dumps(plistlib.loads(path.read_bytes()) | plist), 0o644)
        self.entries[-1]["plist_sha256"] = digest(path)
        if config:
            self.entries[-1]["config_sha256"] = digest(config)
        self.save()

    def enroll_ready_agent(self):
        """A document agent whose project, profile, CLI, prompt and evidence helper all exist."""
        config = self.enroll("agent-job", "agent")
        self.project, self.profile = self.folder("project"), self.folder("profile")
        self.write(self.project / "notes.md", f"{SECRET}\n")
        self.write(self.profile / "config.json", json.dumps({"projects": {str(self.project): "trusted"}}))
        self.cli = self.write(self.home / "fictional-cli", "exit 1\n", 0o700)
        self.helper = self.write(config.with_name("collect.py"), f"raise SystemExit('{SECRET}')\n")
        self.write(config, toml({"freehand": str(self.cli)}) + config.read_text()
                   + toml({"working_directory": str(self.project)}) + "[jobs.evidence]\n"
                   + toml({"helper": "collect.py", "sha256": digest(self.helper), "max_age_seconds": 60,
                           "timeout_seconds": 10}))
        self.environment = {"PATH": "/usr/bin:/bin", "FREEHAND_HOME": str(self.profile)}
        self.repin(config, EnvironmentVariables=self.environment)
        return config

    def enroll_ready_report(self):
        """A report on a fictional volume. Returns usable timeouts; the volume probe is a mock."""
        self.enroll("external-job", "local-timer")
        volume = self.folder("volume")
        self.reports, self.work = self.folder("volume/reports"), self.folder("work")
        self.write(self.reports / "2026-12-18.md", SECRET)
        self.python = self.write(self.home / "fictional-python", "exit 1\n", 0o700)
        self.argv = [str(self.python), "-I", "-B", "-S", "-c", "pass", "a", "b", "c", "tick", "d", "e",
                     str(volume), VOLUME_ID, "f", "g"]
        self.entries[-1]["report_directory"] = str(self.reports)
        self.repin(ProgramArguments=self.argv, WorkingDirectory=str(self.work))
        self.verified = mock.Mock(return_value=True)
        self.never = mock.Mock(side_effect=AssertionError("reports are never run or inspected"))
        for patch in (mock.patch.object(claimed_report, "MOUNT", volume),
                      mock.patch.object(workspace_dispatch, "MOUNT", volume),
                      mock.patch.object(workspace_dispatch, "verified_volume", self.verified),
                      mock.patch.object(claimed_report, "run", self.never),
                      mock.patch.object(claimed_report, "launch", self.never),
                      mock.patch.object(engine, "report_outcome", self.never),
                      mock.patch("os.path.ismount", lambda path: path == volume)):
            patch.start()
            self.addCleanup(patch.stop)
        return self.timeouts()

    def timeouts(self, seconds=5400):
        return {"external-job": {"plistSha256": self.entries[-1]["plist_sha256"], "timeoutSeconds": seconds}}

    def rows(self, holds=None, timeouts=None):
        return {row["id"]: row for row in subject.build(engine, holds, timeouts)["rows"]}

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

    def assert_agent_blocked(self):
        row = self.rows()["agent-job"]
        self.assertEqual((row["source"]["state"], row["blockers"]), ("matched", [subject.INPUTS]))
        for hidden in (SECRET, str(self.project), str(self.profile)):
            self.assertNotIn(hidden, json.dumps(row))
        self.refuse.assert_not_called()

    def test_document_agent_inputs_are_checked_without_running_or_writing(self):
        config = self.enroll_ready_agent()
        before, environment = self.files(), dict(os.environ)
        # The pinned plist decides the profile, not the caller.
        with mock.patch.dict(os.environ, {"FREEHAND_HOME": str(self.home / "missing")}):
            row = self.rows()["agent-job"]
        self.assertEqual((row["blockers"], row["disabled"], row["ownerApproval"], row["timeoutSeconds"]),
                         ([], True, "not recorded", 300))
        self.assertEqual(self.files(), before)
        self.assertEqual(dict(os.environ), environment)
        self.assertFalse(config.with_name(".freehand-scheduler").exists())
        self.refuse.assert_not_called()
        # Declared documents may change between runs; they are not pinned.
        self.write(self.project / "notes.md", "Newer fictional notes\n")
        self.assertEqual(self.rows()["agent-job"]["blockers"], [])
        # Ready inputs clear neither a hold nor an active timer.
        self.loaded.add(self.labels[-1])
        self.assertEqual(self.rows({"agent-job": "Fictional"})["agent-job"]["blockers"],
                         ["old timer still active", "owner hold"])

    def test_document_agent_with_missing_unsafe_or_drifted_inputs_stays_blocked(self):
        config = self.enroll_ready_agent()
        notes, settings = self.project / "notes.md", self.profile / "config.json"
        trusted = json.loads(settings.read_text())
        for name, path, data in (
                ("document encoding", notes, b"\xff"), ("prompt", config.with_name("prompt.md"), b" \n"),
                ("trust", settings, b"{}"), ("settings", settings, b"not json"),
                ("hooks", settings, json.dumps(trusted | {"hooks": {"fictional": ["x"]}}).encode()),
                ("evidence", self.helper, b"raise SystemExit('changed')\n")):
            original, mode = path.read_bytes(), path.stat().st_mode & 0o777
            self.write(path, data, mode)
            with self.subTest(name):
                self.assert_agent_blocked()
            self.write(path, original, mode)
        self.cli.chmod(0o600)
        self.assert_agent_blocked()
        self.cli.chmod(0o700)
        self.assertEqual(self.rows()["agent-job"]["blockers"], [])  # Every change above was undone.
        elsewhere = notes.rename(self.home / "elsewhere.md")
        self.assert_agent_blocked()
        notes.symlink_to(elsewhere)
        self.assert_agent_blocked()

    def test_document_agent_uses_the_pinned_profile_and_config_in_both_passes(self):
        self.enroll_ready_agent()
        source = engine.verify(engine.load_registry()[0])
        other = dataclasses.replace(source, jobs=(dataclasses.replace(source.jobs[0], timeout_seconds=1),))
        with mock.patch.object(engine, "verify", return_value=other):
            self.assert_agent_blocked()
        for outcomes in ([None, ValueError(SECRET)], [ValueError(SECRET), None]):
            with mock.patch.object(runner, "check_files", side_effect=outcomes) as check:
                self.assert_agent_blocked()
            self.assertEqual(check.call_count, 2)
        for changes in ({"FREEHAND_HOME": str(self.folder("other-profile"))}, {"FREEHAND_HOME": "relative"}):
            self.repin(EnvironmentVariables=self.environment | changes)
            with self.subTest(changes), mock.patch.dict(os.environ, {"FREEHAND_HOME": str(self.profile)}):
                self.assert_agent_blocked()

    def test_document_agent_on_the_network_volume_is_refused_before_reading(self):
        config = self.enroll_ready_agent()
        original = config.read_text()
        for old, new in (('"prompt.md"', '"/Volumes/NAS/fictional/prompt.md"'),
                         (f'working_directory = "{self.project}"', 'working_directory = "/Volumes/nas/fictional"')):
            self.assertIn(old, original)
            self.write(config, original.replace(old, new))
            self.repin(config)
            with self.subTest(new), mock.patch.object(runner, "check_files") as check, \
                    mock.patch.object(runner, "read_prompt") as read:
                self.assert_agent_blocked()
                check.assert_not_called()
                read.assert_not_called()
        for path, expected in (("/Volumes/NAS", False), ("/Volumes/Other/../NAS/x", False),
                               ("/System/Volumes/Data/Volumes/NAS/x", False), ("/fictional/NAS/x", True)):
            with self.subTest(path), mock.patch("os.path.realpath", side_effect=str):
                self.assertIs(subject.is_local(path), expected)
        with mock.patch("os.path.realpath", return_value="/Volumes/NAS/x"):
            self.assertFalse(subject.is_local("/fictional/link"))

    def test_report_with_a_bound_timeout_is_checked_by_metadata_only(self):
        timeouts = self.enroll_ready_report()
        before = self.files()
        row = self.rows()["external-job"]
        self.assertEqual((row["blockers"], row["timeoutSeconds"]), ([subject.ADAPTER], None))
        self.verified.assert_not_called()  # Without the option, storage is not touched.
        row = self.rows(timeouts=timeouts)["external-job"]
        self.assertEqual((row["blockers"], row["timeoutSeconds"], row["disabled"], row["ownerApproval"]),
                         ([], 5400, True, "not recorded"))
        self.assertEqual(self.verified.call_args_list, [mock.call(claimed_report.MOUNT, tuple(self.argv))] * 2)
        self.assertEqual(self.rows({"external-job": "Fictional"}, timeouts)["external-job"]["blockers"],
                         ["owner hold"])
        self.assertEqual(self.files(), before)
        self.verified.reset_mock()
        self.loaded.add(self.labels[-1])
        row = self.rows(timeouts=timeouts)["external-job"]
        self.assertEqual((row["blockers"], row["timeoutSeconds"]), (["old timer still active", subject.ADAPTER], None))
        self.loaded.clear()
        plist = self.agents / f"{self.labels[-1]}.plist"
        self.write(plist, plist.read_bytes() + b"\n", 0o644)
        row = self.rows(timeouts=timeouts)["external-job"]
        self.assertEqual((row["blockers"], row["timeoutSeconds"]), (["source drift", subject.ADAPTER], None))
        self.verified.assert_not_called()
        self.never.assert_not_called()
        self.refuse.assert_not_called()

    def test_report_timeout_must_be_usable_and_bound_to_the_plist(self):
        self.enroll("script-job", "script")
        good = self.enroll_ready_report()["external-job"]
        for item in (None, {}, {"timeoutSeconds": 60}, {"plistSha256": good["plistSha256"]},
                     good | {"plistSha256": "0" * 64},
                     *(good | {"timeoutSeconds": value} for value in (True, 0, 43201, 60.0, "60", None))):
            with self.subTest(item):
                row = self.rows(timeouts={} if item is None else {"external-job": item})["external-job"]
                self.assertEqual((row["blockers"], row["timeoutSeconds"]), ([subject.TIMEOUT], None))
        for refused in ([], {"missing-job": good}, {"script-job": good}, {"external-job": 60},
                        {"external-job": good | {"command": "x"}}):
            with self.subTest(refused), self.assertRaises(ValueError):
                subject.build(engine, None, refused)
        self.verified.assert_not_called()
        for seconds in (1, 43200):
            self.assertEqual(self.rows(timeouts=self.timeouts(seconds))["external-job"]["timeoutSeconds"], seconds)

    def test_report_with_unmet_prerequisites_stays_blocked(self):
        timeouts = self.enroll_ready_report()

        def assert_blocked(name, probed):
            self.verified.reset_mock()
            with self.subTest(name):
                row = self.rows(timeouts=timeouts)["external-job"]
                self.assertEqual((row["blockers"], row["timeoutSeconds"]), ([subject.ADAPTER], None))
                self.assertNotIn(str(self.home), json.dumps(row))
                self.assertEqual(self.verified.called, probed)

        for name, path, mode, probed in (("interpreter", self.python, 0o600, False),
                                         ("shared directory", self.reports, 0o770, True),
                                         ("read-only directory", self.reports, 0o500, True)):
            path.chmod(mode)
            assert_blocked(name, probed)
            path.chmod(0o700)
        with mock.patch("os.path.ismount", return_value=False):
            assert_blocked("not mounted", False)
        self.verified.return_value = False
        assert_blocked("other volume", True)
        self.verified.return_value = True
        self.verified.side_effect = [True, False]
        assert_blocked("volume changed between passes", True)
        self.verified.side_effect = None
        self.assertEqual(self.rows(timeouts=timeouts)["external-job"]["blockers"], [])  # All undone.
        self.work.rmdir()
        assert_blocked("working directory", False)
        self.folder("work")
        real = self.reports.rename(self.reports.with_name("real"))
        self.reports.symlink_to(real)
        assert_blocked("linked directory", True)
        self.reports.unlink()
        real.rename(self.reports)
        self.entries[-1]["report_directory"] = str(self.folder("reports"))
        self.save()
        assert_blocked("same name on another volume", False)
        self.entries[-1]["report_directory"] = str(self.reports)
        self.repin(ProgramArguments=[*self.argv, "extra"])
        timeouts = self.timeouts()
        assert_blocked("unsupported command", False)
        self.never.assert_not_called()
        self.refuse.assert_not_called()

    def test_cli_report_timeouts_are_private_and_summarized_without_details(self):
        timeouts = self.enroll_ready_report()
        path = self.write(self.out / "timeouts.json", json.dumps(timeouts))
        code, out, err = self.run_cli("--summary", "--report-timeouts", path)
        self.assertEqual((code, err, json.loads(out)["blocked"]), (0, "", 0))
        self.write(path, "{}")
        code, out, _ = self.run_cli("--summary", "--report-timeouts", path)
        self.assertEqual((code, json.loads(out)["blockers"]), (0, {subject.TIMEOUT: 1}))
        for hidden in (SECRET, VOLUME_ID, str(self.home), "external-job"):
            self.assertNotIn(hidden, out)
        for data, mode in ((json.dumps(timeouts), 0o644), ("null", 0o600), ("[]", 0o600),
                           ('{"external-job": {"timeoutSeconds": 1, "timeoutSeconds": 2}}', 0o600)):
            self.write(path, data, mode)
            with self.subTest(data=data, mode=mode):
                code, out, err = self.run_cli("--summary", "--report-timeouts", path)
                self.assertEqual((code, out), (1, ""))
                self.assertNotIn(str(self.home), err)


if __name__ == "__main__":
    unittest.main()

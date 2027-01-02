"""Offline tests for the claimed report adapter. Fictional data; no real launchd, volume or process."""
from __future__ import annotations

import contextlib
import io
import os
import plistlib
import pwd
import shutil
import signal
import subprocess
import tempfile
import threading
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest import mock

from freehand_scheduler import claimed_report as cr
from freehand_scheduler import local_script as ls
from test_local_script import ALL_DAYS, FakeLaunchd, digest, write

JOB = "fictional-timer"
LABEL = ls.LABEL_PREFIX + JOB
ARGV = ["/fictional/python3", "-B", "/fictional/report.py", "$(touch injected)"]
SLOT = "2026-12-18T09:00:00Z"
DAY = "2026-12-18"
ON_TIME = datetime(2026, 12, 18, 9, 1, tzinfo=UTC)


def send_term():
    """Send this process a real SIGTERM. Whatever handler is installed then decides what happens."""
    signal.raise_signal(signal.SIGTERM)
    return 0


class FakeChild:
    def __init__(self, *results):
        self.results, self.returncode, self.signals = list(results), None, []

    def wait(self, timeout=None):
        result = self.results.pop(0)
        if callable(result):
            result = result()
        if isinstance(result, BaseException):
            raise result
        self.returncode = result
        return result

    def terminate(self):
        self.signals.append("TERM")

    def kill(self):
        self.signals.append("KILL")


class ClaimedReportCase(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.home, True)
        for name in (".config", ".config/freehand-scheduler", "Library", "Library/LaunchAgents",
                     "NAS", "NAS/reports", "work"):
            (self.home / name).mkdir(mode=0o700)
        self.volume = self.home / "NAS"
        self.reports = self.volume / "reports"
        self.fake = FakeLaunchd(self.home / "unused", loaded=False, disabled=True, label=LABEL)
        self.volume_ok = mock.Mock(return_value=True)
        self.popen = mock.Mock(side_effect=self.deliver)
        for patch in (mock.patch("pathlib.Path.home", return_value=self.home),
                      mock.patch.object(ls, "launchctl", self.fake),
                      mock.patch.object(ls, "domain", return_value="gui/501"),
                      mock.patch.object(cr, "MOUNT", self.volume),
                      mock.patch.object(cr.os.path, "ismount", lambda path: path == self.volume),
                      mock.patch.object(subprocess, "Popen", self.popen)):
            patch.start()
            self.addCleanup(patch.stop)
        # Stands in for the caller's handler. Also keeps a missed SIGTERM from ending the test process.
        self.strays = []
        self.caller_handler = lambda *args: self.strays.append(args)
        self.addCleanup(signal.signal, signal.SIGTERM, signal.signal(signal.SIGTERM, self.caller_handler))
        self.register()

    def tearDown(self):
        # After every outcome the caller's handler is back, and no stop reached it during a run.
        self.assertIs(signal.getsignal(signal.SIGTERM), self.caller_handler)
        self.assertEqual(self.strays, [])

    def register(self, *, at="09:00", catch_up=30, reports=None, **changes):
        plist = {"Label": LABEL, "StartInterval": 60, "RunAtLoad": True, "ProgramArguments": ARGV,
                 "WorkingDirectory": str(self.home / "work"), "StandardOutPath": "/fictional/out.log",
                 "EnvironmentVariables": {"PATH": "/opt/fictional/bin:/usr/bin", "TZ": "Etc/UTC"}} | changes
        self.plist = write(self.home / "Library/LaunchAgents" / f"{LABEL}.plist",
                           plistlib.dumps({k: v for k, v in plist.items() if v is not None}), 0o644)
        self.fake.path = self.plist
        self.pin = digest(self.plist)
        self.registry = write(self.home / ".config/freehand-scheduler/registry.toml", (
            f'[[timers]]\nid = "{JOB}"\nkind = "local-timer"\ntimezone = "Etc/UTC"\n{ALL_DAYS}at = "{at}"\n'
            f'catch_up_minutes = {catch_up}\nplist_sha256 = "{self.pin}"\n'
            f'report_directory = "{reports or self.reports}"\n'))

    def leave(self, *, claim=True, report=True):
        """Unreadable files: only metadata can be inspected."""
        if claim:
            write(self.reports / f".{DAY}.claim", "x", 0o000)
        if report:
            write(self.reports / f"{DAY}.md", "x", 0o000)

    def deliver(self, *args, **kwargs):
        self.leave()
        return FakeChild(0)

    def run_report(self, *, job=JOB, pin=None, slot=SLOT, now=ON_TIME, environ=None, **options):
        options.setdefault("volume_ok", self.volume_ok)
        if environ is None:
            environ = {"SCHEDULED_JOB": JOB, "SCHEDULED_SLOT": slot, "FICTIONAL_SECRET": "leak"}
        with contextlib.redirect_stderr(io.StringIO()) as err, contextlib.redirect_stdout(io.StringIO()) as out:
            code = cr.run(job, pin or self.pin, environ=environ,
                          now=now if callable(now) else lambda: now, **options)
        self.assertEqual(out.getvalue(), "")
        for private in (str(self.home), "/fictional", "injected", "leak"):
            self.assertNotIn(private, err.getvalue())
        return code

    def assert_not_run(self, **options):
        self.assertEqual(self.run_report(**options), 3)
        self.popen.assert_not_called()

    def test_delivery_uses_literal_command_and_changes_no_registration(self):
        before = self.plist.read_bytes(), self.registry.read_bytes()
        self.assertEqual(self.run_report(), 0)
        # Exact keywords: no shell, new session or new process group, and no scheduler context.
        self.popen.assert_called_once_with(
            ARGV, cwd=str(self.home / "work"), umask=0o077,
            env={"HOME": pwd.getpwuid(os.getuid()).pw_dir, "PATH": "/opt/fictional/bin:/usr/bin", "TZ": "Etc/UTC"},
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.volume_ok.assert_called_with(self.volume, tuple(ARGV))
        self.assertEqual((self.plist.read_bytes(), self.registry.read_bytes()), before)
        self.assertEqual(self.fake.mutations(), [])

    def test_exit_zero_without_delivery_is_a_failure(self):
        self.popen.side_effect = lambda *a, **k: FakeChild(0)
        self.assertEqual(self.run_report(), 1)

        def claim_only(*args, **kwargs):
            self.leave(report=False)
            return FakeChild(0)
        self.popen.side_effect = claim_only
        self.assertEqual(self.run_report(), 1)
        self.assertEqual(self.popen.call_count, 2)

    def test_unsafe_or_unreadable_metadata_after_exit_is_a_failure(self):
        for result in ("unknown", OSError("/fictional/path")):
            with self.subTest(result=result), \
                    mock.patch.object(ls, "report_outcome", side_effect=[None, result]):
                self.popen.side_effect = lambda *a, **k: FakeChild(0)
                self.assertEqual(self.run_report(), 1)

    def test_failed_command_is_a_failure_even_with_a_report(self):
        def fail(*args, **kwargs):
            self.leave()
            return FakeChild(4)
        self.popen.side_effect = fail
        self.assertEqual(self.run_report(), 1)

    def test_existing_report_or_claim_is_never_replayed_or_claimed(self):
        for files in ({"report": False}, {"claim": False}, {}):
            with self.subTest(files=files):
                self.leave(**files)
                self.assert_not_run()
                for path in self.reports.iterdir():
                    path.unlink()

    def test_slot_must_be_due(self):
        for now in (datetime(2026, 12, 18, 8, 59, 59, tzinfo=UTC), datetime(2026, 12, 18, 9, 30, 1, tzinfo=UTC),
                    datetime(2026, 12, 19, 9, 1, tzinfo=UTC)):
            with self.subTest(now=now):
                self.assert_not_run(now=now)
        self.assert_not_run(slot="2026-12-18T09:01:00Z", now=datetime(2026, 12, 18, 9, 2, tzinfo=UTC))

    def test_catch_up_does_not_cross_into_the_next_report_day(self):
        self.register(at="23:50")
        self.assert_not_run(slot="2026-12-18T23:50:00Z", now=datetime(2026, 12, 19, 0, 5, tzinfo=UTC))

    def test_slot_is_rechecked_directly_before_launch(self):
        times = [ON_TIME, datetime(2026, 12, 18, 9, 31, tzinfo=UTC)]
        self.assert_not_run(now=lambda: times.pop(0))
        self.assertEqual(times, [])

    def test_claim_context_must_be_exact(self):
        for slot in ("", "2026-12-18T09:00:00+00:00", "2026-12-18T09:00:00.000000Z", "2026-12-18T09:00:01Z",
                     "2026-12-18T09:00:00Z\n", "2026-13-18T09:00:00Z"):
            with self.subTest(slot=slot):
                self.assert_not_run(slot=slot)
        self.assert_not_run(environ={})
        self.assert_not_run(environ={"SCHEDULED_JOB": "other-job", "SCHEDULED_SLOT": SLOT})
        self.assert_not_run(job="other-job", environ={"SCHEDULED_JOB": "other-job", "SCHEDULED_SLOT": SLOT})
        self.assert_not_run(job="../bad", environ={"SCHEDULED_JOB": "../bad", "SCHEDULED_SLOT": SLOT})

    def test_only_local_timer_entries_are_accepted(self):
        write(self.registry, f'[[timers]]\nid = "{JOB}"\nkind = "draft"\ntimezone = "Etc/UTC"\n'
                             f'{ALL_DAYS}at = "09:00"\n')
        self.assert_not_run()
        self.registry.unlink()
        self.assert_not_run()

    def test_expected_registered_and_actual_pins_must_agree(self):
        self.assert_not_run(pin="0" * 64)
        write(self.plist, self.plist.read_bytes() + b"\n", 0o644)
        self.assert_not_run()
        self.assert_not_run(pin=digest(self.plist))

    def test_legacy_timer_must_be_paused_and_unloaded(self):
        for loaded, disabled in ((True, False), (True, True), (False, False), (False, None)):
            with self.subTest(loaded=loaded, disabled=disabled):
                self.fake.loaded, self.fake.disabled = loaded, disabled
                self.assert_not_run()
        self.fake.loaded, self.fake.disabled, self.fake.disabled_output = False, True, "garbage\n"
        self.assert_not_run()
        self.volume_ok.assert_not_called()
        self.assertEqual(self.fake.mutations(), [])

    def test_legacy_timer_resumed_during_checks_is_refused(self):
        def resume(*args):
            self.fake.disabled = False
            return True
        self.assert_not_run(volume_ok=resume)

    def test_command_policy(self):
        for changes in ({"ProgramArguments": ["python3", "report.py"]}, {"ProgramArguments": []},
                        {"ProgramArguments": ["/fictional/python3", 1]}, {"ProgramArguments": None},
                        {"ProgramArguments": ["/fictional/python3"] + ["x"] * 64},
                        {"ProgramArguments": ["/fictional/python3", "x" * 4097]},
                        {"Program": "/fictional/other"}, {"UserName": "fictional"}, {"EnableGlobbing": True},
                        {"StandardInPath": "/fictional/input"}, {"LimitLoadToSessionType": "Aqua"},
                        {"FictionalFutureKey": "leak"},
                        {"WorkingDirectory": "work"}, {"WorkingDirectory": None},
                        {"EnvironmentVariables": {"FICTIONAL_TOKEN": "leak"}},
                        {"EnvironmentVariables": {"HOME": "/fictional/home"}},
                        {"EnvironmentVariables": {"PATH": "/usr/bin:"}},
                        {"EnvironmentVariables": {"PATH": "bin:/usr/bin"}},
                        {"EnvironmentVariables": {"TZ": "../fictional"}}):
            with self.subTest(changes=changes):
                self.register(**changes)
                self.assert_not_run()

    def test_every_tolerated_plist_key_is_accepted(self):
        self.register(ProcessType="Background", StandardErrorPath="/fictional/err.log", Umask=0o077)
        self.assertEqual(plistlib.loads(self.plist.read_bytes()).keys(), cr.TOLERATED)
        self.assertEqual(self.run_report(), 0)

    def test_environment_defaults_when_plist_declares_none(self):
        self.register(EnvironmentVariables=None)
        self.assertEqual(self.run_report(), 0)
        self.assertEqual(self.popen.call_args.kwargs["env"],
                         {"HOME": pwd.getpwuid(os.getuid()).pw_dir, "PATH": ls.SAFE_PATH})

    def test_unverified_volume_is_refused_before_report_metadata(self):
        def broken(*args):
            raise RuntimeError(str(self.home))
        with mock.patch.object(ls, "report_outcome") as outcome:
            for check in (None, lambda *a: False, lambda *a: "yes", broken):
                self.assert_not_run(volume_ok=check)
            with mock.patch.object(cr.os.path, "ismount", return_value=False):
                self.assert_not_run()
            self.volume_ok.assert_not_called()
            outcome.assert_not_called()

    def test_destination_must_really_be_on_the_volume(self):
        outside = self.home / "work"
        (self.volume / "link").symlink_to(outside)
        for reports in (outside, self.volume, self.volume / ".." / "work", self.volume / "link",
                        self.volume / "missing"):
            with self.subTest(reports=reports), mock.patch.object(ls, "report_outcome") as outcome:
                self.register(reports=reports)
                self.assert_not_run()
                outcome.assert_not_called()

    def test_volume_lost_during_the_run_is_uncertain(self):
        self.volume_ok.side_effect = [True, False]
        self.assertEqual(self.run_report(), 1)

    def test_command_that_cannot_start_is_not_run(self):
        self.popen.side_effect = FileNotFoundError(2, "missing", "/fictional/python3")
        self.assertEqual(self.run_report(), 3)

    def test_unobservable_child_is_stopped_and_uncertain(self):
        child = FakeChild(ChildProcessError("/fictional/path"), -15)
        self.popen.side_effect = lambda *a, **k: child
        self.assertEqual(self.run_report(), 1)
        self.assertEqual(child.signals, ["TERM"])

    def test_interrupted_child_is_stopped_and_uncertain(self):
        for results, signals in (((KeyboardInterrupt(), -15), ["TERM"]),
                                 ((KeyboardInterrupt(), subprocess.TimeoutExpired("fixture", 3), -9),
                                  ["TERM", "KILL"])):
            with self.subTest(signals=signals):
                child = FakeChild(*results)
                self.popen.side_effect = lambda *a, **k: child
                self.assertEqual(self.run_report(), 1)
                self.assertEqual((child.signals, child.results), (signals, []))

    def test_term_while_waiting_stops_and_reaps_the_child(self):
        def term_again():
            send_term()  # Blocked during cleanup, then ignored.
            return subprocess.TimeoutExpired("fixture", 3)
        for results, signals in (((send_term, -15), ["TERM"]), ((send_term, term_again, -9), ["TERM", "KILL"])):
            with self.subTest(signals=signals):
                child = FakeChild(*results)
                self.popen.side_effect = lambda *a, **k: child
                self.assertEqual(self.run_report(), 1)
                self.assertEqual((child.signals, child.results), (signals, []))

    def test_term_while_starting_still_stops_the_new_child(self):
        child = FakeChild(-15)

        def start(*args, **kwargs):
            send_term()
            return child
        self.popen.side_effect = start
        self.assertEqual(self.run_report(), 1)
        self.assertEqual((child.signals, child.results), (["TERM"], []))

    def test_term_during_preparation_prevents_the_launch(self):
        with self.assertRaises(KeyboardInterrupt):
            self.run_report(volume_ok=lambda *args: send_term() == 0)
        self.popen.assert_not_called()

    def test_term_during_the_delivery_check_is_uncertain(self):
        def check(*args):
            if self.popen.called:
                send_term()
            return True
        self.assertEqual(self.run_report(volume_ok=check), 1)
        self.assertTrue((self.reports / f"{DAY}.md").exists())

    def test_refused_outside_the_main_thread(self):
        codes = []
        worker = threading.Thread(target=lambda: codes.append(self.run_report()))
        worker.start()
        worker.join()
        self.assertEqual(codes, [3])
        self.popen.assert_not_called()


if __name__ == "__main__":
    unittest.main()

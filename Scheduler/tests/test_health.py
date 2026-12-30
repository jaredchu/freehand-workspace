"""Only subprocesses started here are stopped or killed. No real schedules."""
import os
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from freehand_scheduler import health
from freehand_scheduler.events import Milestones, Stage


class HealthTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.path = Path(root.name) / 'runs.sqlite3'
        self.db = sqlite3.connect(self.path)
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE runs(job_id,slot,trigger,started_at,status)')
        self.identity = ('example', 'slot', 'scheduled', 'start')
        self.db.execute("INSERT INTO runs VALUES(?,?,?,?,'running')", self.identity)
        self.db.commit()
        self.file = (self.path.stat().st_dev, self.path.stat().st_ino)
        with patch.object(health, '_process', return_value=(100, 2)):
            Milestones(self.db, self.identity[:3], 'start')(Stage.PROMPT_READ)

    def sample(self):
        return health.sample(self.db, self.identity, self.file)

    def test_must_be_the_only_open_attempt_in_the_original_file(self):
        with patch.object(health, '_process', return_value=(100, 3)) as probe:
            self.assertIsNone(health.sample(self.db, self.identity, (0, 0)))
            self.assertIsNone(health.sample(self.db, (*self.identity[:3], 'other'), self.file))
            self.db.execute("UPDATE runs SET status='succeeded'")
            self.assertIsNone(self.sample())
            self.db.execute("UPDATE runs SET status='running'")
            self.db.execute("INSERT INTO runs VALUES('another','slot','manual','later','running')")
            self.assertIsNone(self.sample())
            probe.assert_not_called()

    def test_absent_reused_or_inaccessible_process(self):
        for state, expected in [((100, 3), 'present'), ((100, 4), 'suspended'), ((100, 5), 'gone'),
                                ((200, 2), 'gone'), ((100, 6), None), (None, None)]:
            with patch.object(health, '_process', return_value=state):
                self.assertEqual(self.sample(), expected)
        for exc, expected in [(ProcessLookupError, 'gone'), (PermissionError, None)]:
            with patch.object(health, '_process', side_effect=exc):
                self.assertEqual(self.sample(), expected)
        self.db.execute('UPDATE run_owners SET pid=-1')
        with patch.object(health, '_process') as probe:
            self.assertIsNone(self.sample())
            probe.assert_not_called()

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS kernel probe')
    def test_disposable_process_suspend_reconnect_and_exit(self):
        child = subprocess.Popen(['/bin/sleep', '30'])
        try:
            info = health._process(child.pid)
            self.assertIsNotNone(info)
            self.db.execute('UPDATE run_owners SET pid=?, birth=?', (child.pid, info[0]))
            self.db.commit()
            for sig, expected in [(None, 'present'), (signal.SIGSTOP, 'suspended'), (signal.SIGCONT, 'present')]:
                if sig:
                    child.send_signal(sig)
                for _ in range(100):
                    if self.sample() == expected:
                        break
                    time.sleep(.01)
                self.assertEqual(self.sample(), expected)
        finally:
            child.kill()
            child.wait(timeout=5)
        self.assertEqual(self.sample(), 'gone')

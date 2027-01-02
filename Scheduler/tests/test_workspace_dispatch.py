"""Synthetic routing, volume and staging checks. No real diskutil, codesign, adapter or NAS."""
import contextlib
import importlib.util
import io
import os
import plistlib
import runpy
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from freehand_scheduler import __main__ as scheduler
from freehand_scheduler import workspace_dispatch as dispatch

REPO = Path(__file__).resolve().parents[2]
NAS = Path('/Volumes/NAS')
EXPECTED = '01234567-89AB-CDEF-0123-456789ABCDEF'
OTHER = 'FEDCBA98-7654-3210-FEDC-BA9876543210'
ARGV = ('/fixture/python3', '-I', '-B', '-S', '-c', 'pass', 'fixture-a', 'fixture-b', 'fixture-c', 'tick',
        'fixture-d', 'fixture-e', '/Volumes/NAS', EXPECTED, 'fixture-f', 'fixture-g')
PIN = 'a' * 64


def changed(index, value):
    return (*ARGV[:index], value, *ARGV[index + 1:])


def reply(code=0, **fields):
    info = {'MountPoint': '/Volumes/NAS', 'VolumeUUID': EXPECTED} | fields
    body = plistlib.dumps({key: value for key, value in info.items() if value is not None})
    return subprocess.CompletedProcess([], code, body, b'')


def adapter(run):
    """Replace the adapter module whether or not the real one has been integrated."""
    return patch.dict(sys.modules, {'freehand_scheduler.claimed_report': SimpleNamespace(run=run)})


class VolumeTests(unittest.TestCase):
    def check(self, result, argv=ARGV, mount=NAS):
        with patch.object(dispatch.subprocess, 'run', side_effect=[result]) as probe:
            return dispatch.verified_volume(mount, argv), probe

    def test_exact_volume_uses_one_bounded_literal_probe(self):
        ok, probe = self.check(reply())
        self.assertIs(ok, True)
        probe.assert_called_once_with(
            ['/usr/sbin/diskutil', 'info', '-plist', '/Volumes/NAS'], stdin=subprocess.DEVNULL,
            capture_output=True, timeout=5, env={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'})

    def test_uuid_comparison_ignores_only_case(self):
        self.assertTrue(self.check(reply(VolumeUUID=EXPECTED.lower()))[0])
        self.assertTrue(self.check(reply(), changed(13, EXPECTED.lower()))[0])

    def test_foreign_empty_or_missing_identity(self):
        for fields in ({'VolumeUUID': OTHER}, {'VolumeUUID': ''}, {'VolumeUUID': None}, {'VolumeUUID': 7},
                       {'VolumeUUID': EXPECTED + '\n'}, {'VolumeUUID': EXPECTED.replace('-', '')},
                       {'MountPoint': ''}, {'MountPoint': None}, {'MountPoint': '/Volumes/NAS-1'},
                       {'MountPoint': '/Volumes/NAS/'}, {'MountPoint': '/'}):
            with self.subTest(fields=fields):
                self.assertIs(self.check(reply(**fields))[0], False)

    def test_failed_timed_out_malformed_or_oversized_probe(self):
        def raw(body):
            return subprocess.CompletedProcess([], 0, body, b'')

        valid = reply().stdout
        oversized = valid + b' ' * dispatch.MAX_PROBE
        self.assertIsInstance(plistlib.loads(oversized), dict)  # Refused for size, not syntax.
        for name, result in (('status', reply(code=1)), ('timeout', subprocess.TimeoutExpired('diskutil', 5)),
                             ('missing', FileNotFoundError()), ('denied', PermissionError()),
                             ('empty', raw(b'')), ('text', raw(b'not a plist')), ('cut', raw(valid[:-20])),
                             ('list', raw(plistlib.dumps([EXPECTED]))), ('oversized', raw(oversized))):
            with self.subTest(name):
                self.assertIs(self.check(result)[0], False)

    def test_unsupported_command_or_mount_never_probes(self):
        commands = [(), ARGV[:-1], (*ARGV, 'extra'), list(ARGV), None, changed(0, 'python3'),
                    changed(1, '-B'), changed(2, '-I'), changed(3, '-s'), changed(4, '-m'),
                    changed(9, 'run'), changed(12, '/Volumes/NAS/'), changed(12, '/Volumes/Other'),
                    changed(5, None), changed(15, 1)]
        commands += [changed(13, value) for value in (
            '', 'NAS', EXPECTED.replace('-', ''), '{' + EXPECTED + '}', EXPECTED + '\n', EXPECTED[:-1] + 'G')]
        cases = [(NAS, argv) for argv in commands]
        cases += [(mount, ARGV) for mount in (Path('/Volumes/Other'), Path('/Volumes/nas'),
                                              Path('/Volumes/NAS/reports'), Path('Volumes/NAS'), '/Volumes/NAS')]
        for mount, argv in cases:
            with self.subTest(mount=mount, argv=argv):
                ok, probe = self.check(reply(), argv, mount)
                self.assertIs(ok, False)
                probe.assert_not_called()


class RoutingTests(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o022))
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))

    def test_report_command_gets_literals_private_umask_and_exact_status(self):
        for code in (0, 1, 75):
            calls = []

            def run(*args, **kwargs):
                calls.append((args, kwargs, os.umask(0o077)))
                return code

            os.umask(0o022)
            out, err = io.StringIO(), io.StringIO()
            with (adapter(run), patch.object(scheduler, 'main') as ordinary,
                  contextlib.redirect_stdout(out), contextlib.redirect_stderr(err)):
                self.assertEqual(dispatch.main(['claimed-report', 'sample; $(id)', PIN]), code)
            ordinary.assert_not_called()
            self.assertEqual(calls, [(('sample; $(id)', PIN), {'volume_ok': dispatch.verified_volume}, 0o077)])
            self.assertEqual((out.getvalue(), err.getvalue()), ('', ''))

    def test_adapter_reaches_the_volume_check(self):
        def run(ident, pin, *, volume_ok):
            return 0 if volume_ok(NAS, ARGV) else 75

        for result, code in ((reply(), 0), (reply(VolumeUUID=OTHER), 75),
                             (subprocess.TimeoutExpired('diskutil', 5), 75)):
            with adapter(run), patch.object(dispatch.subprocess, 'run', side_effect=[result]):
                self.assertEqual(dispatch.main(['claimed-report', 'sample', PIN]), code)

    def test_every_other_command_is_delegated_unchanged(self):
        def run(*args, **kwargs):
            self.fail('Adapter must not run')

        for args in ([], ['--help'], ['list', '--json'], ['script-tick', '/fixture/script.toml'],
                     ['--config', 'jobs.toml', 'launchd-tick'], ['claimed-workload', 'sample', PIN],
                     ['claimed-report'], ['claimed-report', 'sample'], ['claimed-report', 'sample', PIN, 'extra'],
                     ['claimed-repor', 'sample', PIN], ['--', 'claimed-report', 'sample', PIN]):
            with self.subTest(args=args), adapter(run), patch.object(scheduler, 'main', return_value=23) as ordinary:
                self.assertEqual(dispatch.main(args), 23)
                ordinary.assert_called_once_with(args)

    def test_process_arguments_are_the_default(self):
        with patch.object(sys, 'argv', ['entry', 'list']), patch.object(scheduler, 'main', return_value=0) as ordinary:
            self.assertEqual(dispatch.main(), 0)
        ordinary.assert_called_once_with(['list'])

    def test_real_help_is_identical(self):
        def output(main):
            out = io.StringIO()
            with contextlib.redirect_stdout(out), self.assertRaises(SystemExit) as stopped:
                main(['--help'])
            return stopped.exception.code, out.getvalue()

        self.assertEqual(output(dispatch.main), output(scheduler.main))


class StagingTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location('stage_preview_fixture', REPO / 'Packaging/stage_preview.py')
        self.tool = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.tool)

    def test_added_modules_are_separate_and_present_or_pending(self):
        self.assertEqual(self.tool.ADDED_MODULES, ('claimed_workload', 'claimed_report', 'workspace_dispatch'))
        self.assertTrue(set(self.tool.MODULES).isdisjoint(self.tool.ADDED_MODULES))
        package = REPO / 'Scheduler/freehand_scheduler'
        missing = {name for name in (*self.tool.MODULES, *self.tool.ADDED_MODULES)
                   if not (package / f'{name}.py').is_file()}
        # These two arrive with separate patches. Staging refuses to finish without them.
        self.assertLessEqual(missing, {'claimed_workload', 'claimed_report'})

    def fixture(self, root):
        """Build only the inputs that stage() reads. Module contents are markers, never imported."""
        tool, source, scratch = self.tool, root / 'source', root / 'scratch'

        def put(path, data):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)

        for name in (*tool.MODULES, *tool.ADDED_MODULES):
            put(source / f'Scheduler/freehand_scheduler/{name}.py', f'# {name}\n'.encode())
        put(source / 'Scheduler/pyproject.toml', f'[project]\nversion = "{tool.VERSION}"\n'.encode())
        for path in ('Scheduler/LICENSE', 'LICENSE', 'docs/kitty-adwaita-LICENSE.txt'):
            put(source / path, b'notice')
        markers = [tool.IDENTIFIER, 'freehand_scheduler.draft', 'com.jaredchu.FreehandWorkspace.DailyScriptPilot']
        for name in ('schedule_snapshot.py', 'schedule_ask.py'):
            data = f'# {name}\n'.encode()
            put(source / 'Tools' / name, data)
            put(scratch / 'release' / tool.BRIDGE / name, data)
            markers.append(tool.hashlib.sha256(data).hexdigest())
        put(scratch / 'release/freehand-workspace', '\n'.join(markers).encode())
        put(scratch / 'release' / tool.HELPER, b'helper')
        put(scratch / 'release' / tool.RUNNER, b'freehand-script-scheduler agent-plist STATE LABEL')
        for dep in ('SwiftTerm', 'swift-argument-parser', 'swift-png', 'h'):
            put(scratch / 'checkouts' / dep / ('LICENSE.txt' if dep == 'swift-argument-parser' else 'LICENSE'), b'notice')
        return source, scratch

    def stage(self, root, source, scratch):
        signed = subprocess.CompletedProcess([], 0, b'', b'CDHash=' + b'a' * 40 + b'\n')
        with patch.object(self.tool, 'ROOT', source), patch.object(self.tool.subprocess, 'run', return_value=signed):
            return self.tool.stage(scratch, root / 'preview')

    def test_staged_engine_is_complete_and_enters_through_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source, scratch = self.fixture(root)
            engine = self.stage(root, source, scratch) / 'Contents/Resources/Scheduler'
            names = (*self.tool.MODULES, *self.tool.ADDED_MODULES)
            package = engine / 'freehand_scheduler'
            self.assertEqual({path.name for path in package.iterdir()}, {f'{name}.py' for name in names})
            for name in names:
                self.assertEqual((package / f'{name}.py').read_bytes(), f'# {name}\n'.encode())
            entry = engine / '__main__.py'
            self.assertEqual(entry.read_text(),
                             'from freehand_scheduler.workspace_dispatch import main\nraise SystemExit(main())\n')
            with patch.object(dispatch, 'main', return_value=23) as main, self.assertRaises(SystemExit) as stopped:
                runpy.run_path(str(entry), run_name='__main__')
            main.assert_called_once_with()
            self.assertEqual(stopped.exception.code, 23)

    def test_staging_refuses_any_missing_added_module(self):
        for name in self.tool.ADDED_MODULES:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory).resolve()
                source, scratch = self.fixture(root)
                (source / f'Scheduler/freehand_scheduler/{name}.py').unlink()
                with self.assertRaises(FileNotFoundError):
                    self.stage(root, source, scratch)


if __name__ == '__main__':
    unittest.main()

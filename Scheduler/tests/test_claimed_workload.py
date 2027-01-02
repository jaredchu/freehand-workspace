"""Claimed-slot dispatch with fictional jobs, a fake ACP program and simulated launchd only."""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import io
import json
import os
import plistlib
import runpy
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import patch

from freehand_scheduler import __main__ as engine
from freehand_scheduler import claimed_workload as cw
from freehand_scheduler import local_script as ls
from test_local_script import FakeLaunchd, digest, write
from test_native import CLI

LABEL = ls.LABEL_PREFIX + 'user'  # Differs from the job ID, as an existing installation may.
SLOT = datetime(2026, 1, 2, 10, tzinfo=UTC)
KEY = '2026-01-02T10:00:00.000000+00:00'
NOW = SLOT + timedelta(minutes=1)
STAGER = Path(__file__).resolve().parents[2] / 'Packaging/stage_preview.py'


def clock_class(current):
    class Clock(datetime):
        @classmethod
        def now(cls, tz=None):
            return current[0]
    return Clock


class ClaimCase(unittest.TestCase):
    kind: str
    job_id: str
    calendar: dict

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.profile = self.root / 'profile'
        self.profile.mkdir()
        self.registry = self.root / '.config/freehand-scheduler/registry.toml'
        self.agents = self.root / 'Library/LaunchAgents'
        for directory in (self.registry.parent, self.agents):
            directory.mkdir(parents=True)
            directory.parent.chmod(0o700)
            directory.chmod(0o700)
        self.fake = FakeLaunchd(self.agents / f'{LABEL}.plist', loaded=False, disabled=True, label=LABEL)
        for item in (patch.dict(os.environ, HOME=str(self.root), FREEHAND_HOME=str(self.profile)),
                     patch.object(ls, 'launchctl', self.fake)):
            item.start()
            self.addCleanup(item.stop)

    def enroll(self, *others, tail=None, environment=None, plist=None, **changes):
        """Write the fictional old plist and a registry holding this job's entry, then `others`."""
        fields = {'id': self.job_id, 'kind': self.kind, 'label_suffix': 'user', **self.calendar,
                  'config': str(self.path), 'config_sha256': digest(self.path), **changes}
        label = ls.LABEL_PREFIX + (fields['label_suffix'] or fields['id'])
        command = ['--config', str(self.path), 'launchd-tick'] if self.kind == 'scheduler' else [
            'script-tick', str(self.path)]
        self.plist = write(self.agents / f'{label}.plist', plistlib.dumps({
            'Label': label, 'StartInterval': 60,
            'ProgramArguments': ['/fictional/python3', '-B', '-m', 'freehand_scheduler', *(tail or command)],
            'EnvironmentVariables': environment or {'PATH': '/usr/bin:/bin', 'FREEHAND_HOME': str(self.profile)},
            **(plist or {})}), 0o644)
        self.entry = {'plist_sha256': digest(self.plist), **fields}
        self.register(self.entry, *others)

    def register(self, *entries):
        write(self.registry, ''.join('[[timers]]\n' + ''.join(
            f'{k} = {json.dumps(v)}\n' for k, v in entry.items() if v is not None) for entry in entries))

    def environment(self, **changes):
        return {'SCHEDULED_JOB': self.job_id, 'SCHEDULED_SLOT': '2026-01-02T10:00:00Z', **changes}

    def claim(self, *, kind=None, label=LABEL, sha=None, path=None, now=NOW, **environ):
        with contextlib.redirect_stderr(io.StringIO()):
            return cw.run(kind or self.kind, label, path or str(self.path), sha or digest(self.path),
                          environ=self.environment(**environ), now=now)

    def refused(self, pattern='', **kwargs):
        with self.assertRaisesRegex(ls.NotRun, pattern):
            self.claim(**kwargs)

    def cli(self, *extra):
        out, err = io.StringIO(), io.StringIO()
        mask, handler = os.umask(0o077), signal.getsignal(signal.SIGTERM)
        try:
            with patch.dict(os.environ, self.environment()), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = engine.main([*extra, 'claimed-workload', self.kind, LABEL, str(self.path), digest(self.path)])
        finally:
            os.umask(mask)
            signal.signal(signal.SIGTERM, handler)
        return code, out.getvalue() + err.getvalue()

    def query(self, sql='SELECT status, error FROM runs ORDER BY rowid'):
        with contextlib.closing(sqlite3.connect(self.state / 'runs.sqlite3')) as db:
            return db.execute(sql).fetchall()

    @contextlib.contextmanager
    def busy(self):
        self.state.mkdir(parents=True, mode=0o700)
        self.state.parent.chmod(0o700)
        with (self.state / 'runner.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def check_common_refusals(self):
        """None of these may create the old state directory or ledger."""
        cases = [dict(now=SLOT - timedelta(seconds=1)), dict(now=SLOT + timedelta(minutes=31)),
                 dict(now=NOW + timedelta(days=1)), dict(sha='0' * 64), dict(sha=digest(self.path).upper()),
                 dict(sha='short'), dict(path='relative.toml'), dict(path=str(self.path) + '/'),
                 dict(path=str(self.root / 'missing.toml')), dict(kind='draft'),
                 dict(kind='script' if self.kind == 'scheduler' else 'scheduler'),
                 dict(SCHEDULED_JOB='other'), dict(SCHEDULED_JOB='Bad_Job'), dict(SCHEDULED_JOB='')]
        cases += [dict(label=label) for label in (ls.LABEL_PREFIX, 'com.example.user', LABEL + '\n', LABEL + '/x')]
        cases += [dict(SCHEDULED_SLOT=slot) for slot in (
            '', '2026-01-02T10:00:30Z', '2026-01-02T10:00:00+00:00', '2026-01-02T10:00:00.000000Z',
            '2026-01-02T10:00Z', '2026-01-02 10:00:00Z', '2026-02-30T10:00:00Z', KEY,
            '2026-01-02T09:59:00Z', '2026-01-02T10:01:00Z', '2026-01-01T10:00:00Z')]
        for case in cases:
            with self.subTest(case=case):
                self.refused(**case)
                self.assertFalse(self.state.exists())
        link = self.root / 'link.toml'
        link.symlink_to(self.path)
        self.refused('symlinks', path=str(link))
        self.assertFalse(self.state.exists())

    def check_paused_required(self):
        for loaded, disabled, output in ((True, True, None), (True, False, None), (False, False, None),
                                         (False, None, None), (False, True, ''), (False, True, 'garbage\n')):
            self.fake.loaded, self.fake.disabled, self.fake.disabled_output = loaded, disabled, output
            with self.subTest(loaded=loaded, disabled=disabled, output=output):
                self.refused('LaunchAgent')
        for code in (-1, 0, 1):
            with patch.object(ls, 'launchctl', lambda *args, code=code: (code, '')):
                self.refused('LaunchAgent')
        self.assertEqual(self.fake.mutations(), [])
        self.assertFalse(self.state.exists())

    def check_registration_required(self):
        """Every mismatch is refused before launchd is asked and before any state exists."""
        other = {**self.entry, 'id': 'other-job', 'label_suffix': None, 'config': str(self.root / 'other.toml')}
        default_label = ls.LABEL_PREFIX + self.job_id
        wrong_kind = 'script' if self.kind == 'scheduler' else 'scheduler'

        # The registry names the alias, so the default label is wrong, and the reverse.
        self.refused('label', label=default_label)
        self.enroll(label_suffix=None)
        self.refused('label')
        # Another registered job's label is not evidence for this one, even if that job is paused.
        self.enroll(other)
        self.refused('label', label=ls.LABEL_PREFIX + 'other-job')

        registries = {
            'not a registered': [other],
            'another kind': [{**self.entry, 'kind': wrong_kind}],
            'config path': [{**self.entry, 'config': str(self.root / 'moved.toml')}],
            'SHA-256': [{**self.entry, 'config_sha256': '0' * 64}],
            'plist digest': [{**self.entry, 'plist_sha256': '0' * 64}],
            'schedule differs': [{**self.entry, 'at': '10:01'}],
            'schedule': [{**self.entry, 'catch_up_minutes': 14}],
            'Config schedule': [{**self.entry, 'timezone': 'Europe/London'}],
            'differs from the registry': [{**self.entry, 'weekdays': ['fri', 'sat']}],
            'registry is missing or invalid': [self.entry, self.entry],
        }
        for alias in (str(self.path), str(self.path).upper(), f'{self.root}/x/../{self.path.name}'):
            registries[f'more than once|{alias}'] = [self.entry, {**other, 'config': alias}]
        for pattern, entries in registries.items():
            with self.subTest(pattern=pattern):
                self.register(*entries)
                self.refused(pattern)

        for pattern, changes in (
                ('command', dict(tail=['--config', str(self.root / 'other.toml'), 'launchd-tick'])),
                ('command', dict(tail=['script-tick', str(self.root / 'other.toml')])),
                ('command', dict(tail=['status'])),
                ('plist schedule', dict(plist={'StartInterval': 120})),
                ('plist schedule', dict(plist={'StartCalendarInterval': {'Hour': 10}})),
                ('plist label', dict(plist={'Label': default_label})),
                ('PATH', dict(environment={'PATH': 'relative:/bin'})),
                ('FREEHAND_HOME', dict(environment={'FREEHAND_HOME': 'relative'})),
                ('HOME', dict(environment={'HOME': 5})),
                ('TZ', dict(environment={'TZ': ':/fictional/zone'}))):
            with self.subTest(changes=changes):
                self.enroll(**changes)
                self.refused(pattern)

        self.enroll()
        write(self.plist, self.plist.read_bytes() + b'\n', 0o644)
        self.refused('plist digest')
        self.plist.unlink()
        self.refused('missing')
        self.registry.unlink()
        self.refused('registry')
        self.assertEqual(self.fake.calls, [])
        self.assertFalse(self.state.exists())

        # Right registration, but launchd reports only another job as disabled.
        self.enroll(other)
        self.fake.label = ls.LABEL_PREFIX + 'other-job'
        self.refused('LaunchAgent is not confirmed')
        self.assertFalse(self.state.exists())

    def check_config_aliases(self):
        """Another entry may not reach the approved config by any name; unrelated entries are harmless."""
        def sibling(ident, config):
            return {**self.entry, 'id': ident, 'label_suffix': None, 'config': str(config)}

        final, parent = self.root / 'final-link.toml', self.root / 'parent-link'
        final.symlink_to(self.path)
        parent.symlink_to(self.root, target_is_directory=True)
        for alias in (final, parent / self.path.name, parent / final.name):
            with self.subTest(alias=alias.name, parent=alias.parent.name):
                self.register(self.entry, sibling('other-job', alias))
                self.refused('more than once')

        hard = self.root / 'hard-link.toml'
        try:
            os.link(self.path, hard)
        except OSError:
            pass  # This volume has no hard links.
        else:
            self.assertTrue(cw.same_config(hard, self.path))
            self.register(self.entry, sibling('other-job', hard))
            self.refused('single-link')  # The approved read already refuses a config with a second link.
            hard.unlink()
        self.assertEqual(self.fake.calls, [])
        self.assertFalse(self.state.exists())

        copy = write(self.root / 'copy.toml', self.path.read_bytes())  # Same bytes, but another file.
        copy_link, dangling, loop = (self.root / f'{name}.toml' for name in ('copy-link', 'dangling', 'loop'))
        copy_link.symlink_to(copy)
        dangling.symlink_to(self.root / 'absent-target.toml')
        loop.symlink_to(loop)
        harmless = (copy, copy_link, dangling, loop, self.root / 'absent.toml',
                    self.root / 'absent' / self.path.name, self.path / 'below-a-file.toml')
        for config in harmless:
            with self.subTest(harmless=config.name):
                self.assertFalse(cw.same_config(config, self.path))
        self.register(self.entry, *(sibling(f'other-{n}', config) for n, config in enumerate(harmless)))
        self.assertEqual(self.claim(), 0)


class SchedulerClaimTests(ClaimCase):
    kind, job_id = 'scheduler', 'fiction'
    calendar = dict(timezone='UTC', weekdays=list(ls.WEEKDAYS), at='10:00', catch_up_minutes=30)

    def setUp(self):
        super().setUp()
        self.project = self.root / 'fictional project'
        self.project.mkdir()
        write(self.profile / 'config.json', json.dumps({'projects': {str(self.project): 'trusted'}}))
        self.case = write(self.profile / 'case', 'normal')
        write(self.root / 'cli', f'#!{sys.executable}\n' + CLI, 0o700)
        self.prompt = write(self.root / 'prompt.md', 'Fictional task')
        self.path = self.root / 'jobs.toml'
        self.state = self.root / '.freehand-scheduler'
        self.config()

    def config(self, extra='', **changes):
        fields = dict(id='fiction', mode='native', enabled=True, at='10:00', model='fixture', effort='high',
                      working_directory=str(self.project), prompt_file='prompt.md',
                      prompt_sha256=hashlib.sha256(b'Fictional task').hexdigest(),
                      allow_user_commands=True, timeout_seconds=5)
        write(self.path, 'timezone="UTC"\nfreehand="cli"\n[[jobs]]\n' + ''.join(
            f'{k}={json.dumps(v)}\n' for k, v in {**fields, **changes}.items() if v is not None) + extra)
        self.enroll()
        return engine.read_config(self.path)

    def test_exact_slot_runs_once_under_existing_key(self):
        self.assertEqual(self.claim(), 0)
        self.assertEqual(self.query('SELECT job_id, slot, trigger, status, report FROM runs'),
                         [('fiction', KEY, 'scheduled', 'succeeded', 'Final answer')])
        self.assertEqual(json.loads((self.profile / 'metadata.json').read_text())['SCHEDULED_SLOT'], KEY)
        # Only the named label, in this user's GUI domain, and nothing that changes launchd.
        self.assertEqual(self.fake.calls, [('print', f'{ls.domain()}/{LABEL}'), ('print-disabled', ls.domain())])
        self.refused('already has a run')
        self.assertEqual((self.project / 'fictional.txt').read_text(), 'x')
        self.assertEqual(len(self.query()), 1)

    def test_old_timer_result_is_not_relabelled(self):
        for day, case, expected in ((0, 'normal', 0), (1, 'quiet', 0), (2, 'unfinished', 1)):
            with self.subTest(case=case):
                self.case.write_text(case)
                now = NOW + timedelta(days=day)
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(engine.execute(self.config(), now=now), expected)
                before = self.query()
                slot = (SLOT + timedelta(days=day)).strftime('%Y-%m-%dT%H:%M:%SZ')
                self.refused('already has a run', now=now, SCHEDULED_SLOT=slot)
                self.assertEqual(self.query(), before)

    def test_refusals_leave_no_state(self):
        self.check_common_refusals()
        self.assertFalse((self.profile / 'version_checked').exists())

    def test_old_timer_must_be_paused(self):
        self.check_paused_required()
        self.assertFalse((self.profile / 'version_checked').exists())

    def test_exact_registration_is_required(self):
        self.check_registration_required()
        self.assertFalse((self.profile / 'version_checked').exists())

    def test_config_aliases_are_duplicates(self):
        self.check_config_aliases()
        self.assertEqual(len(self.query()), 1)

    def test_only_allowlisted_plist_environment_reaches_the_run(self):
        # No freehand key: the CLI is found only through the PATH of the old plist.
        tools = self.root / 'tools'
        tools.mkdir()
        (self.root / 'cli').rename(tools / 'freehand')
        write(self.path, self.path.read_text().replace('freehand="cli"\n', ''))
        home = self.root / 'plist home'
        home.mkdir()
        self.enroll(environment={
            'PATH': f'{tools}:/usr/bin:/bin', 'FREEHAND_HOME': str(self.profile), 'TZ': 'Etc/UTC', 'HOME': str(home),
            'PYTHONPATH': '/fictional/python', 'LC_ALL': 'fictional', 'FICTIONAL_API_KEY': 'secret'})
        build, seen = engine.freehand_environment, []

        def record(*args, **kwargs):
            child = build(*args, **kwargs)
            seen.append(({key: os.environ.get(key) for key in cw.RUNTIME}, child))
            return child

        ambient = dict(PATH='/fictional/bin', FREEHAND_HOME='/fictional/profile', TZ='Asia/Tokyo')
        with patch.dict(os.environ, ambient), patch.object(engine, 'freehand_environment', record):
            self.assertEqual(self.claim(), 0)
            self.assertEqual({key: os.environ[key] for key in ambient}, ambient)  # Restored.
            self.assertEqual(os.environ['HOME'], str(self.root))
        (runtime, child), = seen
        self.assertEqual(runtime, {'PATH': f'{tools}:/usr/bin:/bin', 'FREEHAND_HOME': str(self.profile),
                                   'TZ': 'Etc/UTC', 'HOME': str(home)})
        self.assertEqual((child['FREEHAND_HOME'], child['HOME']), (str(self.profile), str(home)))
        self.assertNotIn('/fictional/bin', child['PATH'].split(os.pathsep))
        self.assertLessEqual(child.keys(), {'PATH', 'FREEHAND_HOME', 'HOME', 'USER', 'LOGNAME', 'TMPDIR',
                                            'SCHEDULED_JOB', 'SCHEDULED_SLOT', 'SCHEDULED_PROJECT',
                                            'SCHEDULED_DEADLINE_MONOTONIC'})

    def test_caller_environment_is_not_used_for_missing_plist_values(self):
        self.enroll(environment={'PYTHONPATH': '/fictional/python'})
        seen = {}

        def capture(config, **kwargs):
            seen.update({key: os.environ.get(key) for key in cw.RUNTIME})
            return 0

        with patch.dict(os.environ, TZ='Asia/Tokyo', PATH='/fictional/bin'), \
                patch.object(engine, 'check_files'), patch.object(engine, 'execute', capture):
            self.assertEqual(self.claim(), 0)
        self.assertEqual(seen, {'PATH': ls.SAFE_PATH, 'FREEHAND_HOME': None, 'TZ': None, 'HOME': str(self.root)})

    def test_disabled_changed_or_untrusted_inputs_refuse_before_ledger(self):
        approved = digest(self.path)
        self.config(timeout_seconds=6)
        self.refused('SHA-256', sha=approved)
        self.config(enabled=False)
        self.refused('disabled')
        self.config()
        self.prompt.write_text('Changed task')
        self.refused('inputs')
        self.prompt.write_text('Fictional task')
        write(self.profile / 'config.json', '{}')
        self.refused('inputs')
        self.assertFalse(self.state.exists())
        self.assertFalse((self.profile / 'version_checked').exists())

    def test_config_is_parsed_from_the_approved_read(self):
        read = ls.read_private

        def replace_after_read(path, *args, **kwargs):
            payload = read(path, *args, **kwargs)
            if path == self.path:
                path.write_text('replaced = true\n')
            return payload

        approved = digest(self.path)
        with patch.object(ls, 'read_private', replace_after_read):
            self.assertEqual(self.claim(sha=approved), 0)

    def test_config_with_another_job_is_refused(self):
        self.config(extra='[[jobs]]\nid="other"\nenabled=false\nat="10:00"\nprompt_file="prompt.md"\n')
        self.refused('exactly the claimed job')
        self.config(id='other')
        self.refused('exactly the claimed job')
        self.assertFalse(self.state.exists())

    def test_document_agent_uses_existing_runner(self):
        write(self.project / 'notes.md', 'Fictional notes')
        self.config(mode='agent', read_files=['notes.md'], prompt_sha256=None, allow_user_commands=None)
        for outcome, expected in ((True, 0), (False, 1)):
            with self.subTest(outcome=outcome), patch.object(engine, 'run_job', return_value=outcome) as run_job:
                self.assertEqual(self.claim(), expected)
                run_job.assert_called_once()
                _, _, job, slot, trigger = run_job.call_args.args
                self.assertEqual((job.id, job.mode, slot, trigger), ('fiction', 'agent', KEY, 'scheduled'))
                self.assertEqual(run_job.call_args.kwargs, {'claimed': True})

    def test_busy_is_not_success(self):
        with self.busy():
            self.refused('lock')
            self.assertEqual(engine.execute(engine.read_config(self.path), now=NOW), 0)  # Unchanged tick.
        self.assertFalse((self.state / 'runs.sqlite3').exists())

    def test_window_is_rechecked_with_real_clock_after_lock(self):
        cfg = engine.read_config(self.path)
        for later in (SLOT + timedelta(minutes=30, seconds=1), SLOT - timedelta(seconds=1)):
            current = [NOW]

            def advance(config):
                current[0] = later

            with self.subTest(later=later), patch.object(engine, 'datetime', clock_class(current)), \
                    patch.object(engine, 'check_executable', advance):
                with self.assertRaisesRegex(ls.NotRun, 'window ended'):
                    engine.execute(cfg, claimed=('fiction', SLOT))
                self.assertEqual(self.query(), [])

    def test_claim_cannot_be_manual(self):
        with self.assertRaisesRegex(ValueError, 'never a manual run'):
            engine.execute(engine.read_config(self.path), 'fiction', now=NOW, claimed=('fiction', SLOT))
        self.assertFalse(self.state.exists())

    def test_timeout_cancels_and_fails(self):
        self.config(timeout_seconds=1)
        self.case.write_text('stall')
        self.assertEqual(self.claim(), 1)
        self.assertTrue((self.profile / 'cancelled').exists())
        self.assertEqual(self.query('SELECT status FROM runs'), [('failed',)])
        self.refused('already has a run')

    def test_command_outcome_is_private_and_duplicate_is_distinct(self):
        with patch.object(ls, 'utcnow', lambda: NOW), patch.object(engine, 'datetime', clock_class([NOW])):
            code, text = self.cli()
            self.assertEqual((code, text), (0, 'claimed-workload: succeeded\n'))
            code, text = self.cli()
            self.assertEqual(code, cw.NOT_RUN)
            self.assertNotIn('succeeded', text)
            self.assertNotIn('Final answer', text)
            self.assertNotIn(str(self.root), text)

    def test_command_does_not_quote_engine_errors(self):
        def fail(*args, **kwargs):
            print('private report text', file=sys.stderr)
            return False

        with patch.object(ls, 'utcnow', lambda: NOW), patch.object(engine, 'datetime', clock_class([NOW])), \
                patch.object(engine, 'run_job', fail):
            self.assertEqual(self.cli(), (1, 'claimed-workload: failed; see the job ledger\n'))
        for error in (ValueError('private path'), RuntimeError('private path'), sqlite3.OperationalError('private')):
            with self.subTest(error=error), patch.object(ls, 'utcnow', lambda: NOW), \
                    patch.object(engine, 'execute', side_effect=error):
                self.assertEqual(self.cli(), (1, 'claimed-workload: outcome not confirmed; see the job ledger\n'))

    def test_command_line_contract(self):
        with self.assertRaises(SystemExit) as stopped:
            self.cli('--config', str(self.path))
        self.assertEqual(stopped.exception.code, 2)
        out = io.StringIO()
        with patch('signal.signal'), patch('os.umask'), contextlib.redirect_stdout(out), \
                self.assertRaises(SystemExit) as stopped:
            engine.main(['claimed-workload', '--help'])
        self.assertEqual(stopped.exception.code, 0)
        text = ' '.join(out.getvalue().split())
        self.assertIn('clear any hold', text)
        self.assertNotIn('--now', text)


class ScriptClaimTests(ClaimCase):
    kind, job_id = 'script', 'fictional-script'
    calendar = dict(timezone='Etc/UTC', weekdays=['fri'], at='10:00', catch_up_minutes=15)

    def setUp(self):
        super().setUp()
        self.out = self.root / 'out.txt'
        self.script = write(self.root / 'job.sh', 'printf "%s\\n" "$SCHEDULED_SLOT" >> "$1"\n', 0o700)
        self.path = self.root / 'script.toml'
        self.state = self.root / '.local-script-state' / self.job_id
        self.config()

    def leftovers(self):
        return sorted(p.name for p in self.state.iterdir() if not p.name.startswith('runs.sqlite3'))

    def config(self, enabled='true', timeout=30):
        write(self.path, (
            f'id = "{self.job_id}"\nenabled = {enabled}\nallow_script = true\nscript = "{self.script}"\n'
            f'arguments = ["{self.out}"]\nsha256 = "{digest(self.script)}"\ntimezone = "Etc/UTC"\n'
            f'weekdays = ["fri"]\nat = "10:00"\ngrace_minutes = 15\ntimeout_seconds = {timeout}\n'))
        self.enroll()

    def test_exact_slot_runs_once_under_existing_key(self):
        self.assertEqual(self.claim(), 0)
        self.refused('already has a run')
        self.assertEqual(self.out.read_text(), KEY + '\n')
        self.assertEqual(self.query('SELECT job_id, slot, trigger, status FROM runs'),
                         [(self.job_id, KEY, 'scheduled', 'succeeded')])
        self.assertEqual(self.fake.mutations(), [])
        self.assertEqual(self.leftovers(), ['runner.lock'])

    def test_script_runs_from_private_named_copy(self):
        # Reading stdin must not consume the script, and the approved path is never executed itself.
        write(self.script, 'printf "%s\\n" "$0" "$#" "$PWD" > "$1"\n/bin/ls -l "$0" >> "$1"\n'
                           '/bin/cat > /dev/null\necho end >> "$1"\n', 0o700)
        self.config()
        launch, sources = ls.launch_script, []

        def replace_original(job, source, *args):
            sources.append(source)
            write(self.script, 'echo replaced > "$1"\n', 0o700)
            return launch(job, source, *args)

        with patch.object(ls, 'launch_script', replace_original):
            self.assertEqual(self.claim(), 0)
        name, count, cwd, listing, end = self.out.read_text().splitlines()
        self.assertEqual((name, count, cwd, end), (str(sources[0]), '1', str(self.root), 'end'))
        self.assertEqual(Path(name).parent, self.state)
        self.assertTrue(listing.startswith('-rw-------'), listing)
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.leftovers(), ['runner.lock'])

    def test_timeout_stops_script_and_removes_copy(self):
        write(self.script, 'echo started > "$1"\nsleep 30\necho late >> "$1"\n', 0o700)
        self.config(timeout=1)
        started = time.monotonic()
        self.assertEqual(self.claim(), 1)
        self.assertLess(time.monotonic() - started, 15)
        self.assertEqual(self.out.read_text(), 'started\n')
        self.assertEqual(self.query(), [('failed', 'Timed out; process group stopped')])
        self.assertEqual(self.leftovers(), ['runner.lock'])
        self.refused('already has a run')

    def test_stop_reaps_script_and_removes_copy(self):
        write(self.script, 'exec /bin/sleep 10\n', 0o700)
        self.config()
        spawn, children = subprocess.Popen, []

        def spawn_and_stop(*args, **kwargs):
            children.append(spawn(*args, **kwargs))
            signal.raise_signal(signal.SIGTERM)
            return children[-1]

        previous = signal.signal(signal.SIGTERM, engine.handle_stop)
        try:
            with patch.object(ls.subprocess, 'Popen', spawn_and_stop), self.assertRaises(KeyboardInterrupt):
                self.claim()
        finally:
            signal.signal(signal.SIGTERM, previous)
        child, = children
        self.assertIsNotNone(child.returncode)
        self.assertEqual(self.query(), [('interrupted', 'Tick received a stop signal')])
        self.assertEqual(self.leftovers(), ['runner.lock'])

    def test_old_tick_result_is_not_relabelled(self):
        # Simulate only the old launch: on some macOS volumes Bash hangs opening its /dev/fd source.
        with contextlib.redirect_stderr(io.StringIO()), \
                patch.object(ls, 'launch_script', return_value=('succeeded', None)) as launch:
            self.assertEqual(ls.tick(self.path, now=NOW), 0)
            before = self.query('SELECT * FROM runs')
            self.refused('already has a run')
            self.assertEqual(ls.tick(self.path, now=NOW), 0)  # Unchanged tick.
        launch.assert_called_once()
        self.assertIsInstance(launch.call_args.args[1], int)  # The old tick still passes a descriptor.
        self.assertEqual(self.query('SELECT * FROM runs'), before)
        self.assertEqual(self.query('SELECT slot FROM runs'), [(KEY,)])
        self.assertFalse(self.out.exists())

    def test_exact_registration_is_required(self):
        self.check_registration_required()
        self.assertFalse(self.out.exists())

    def test_config_aliases_are_duplicates(self):
        self.check_config_aliases()
        self.assertEqual(self.out.read_text(), KEY + '\n')

    def test_refusals_leave_no_state(self):
        self.check_common_refusals()
        self.assertFalse(self.out.exists())

    def test_old_timer_must_be_paused(self):
        self.check_paused_required()
        self.assertFalse(self.out.exists())

    def test_disabled_drift_and_access_refuse_before_ledger(self):
        self.config(enabled='false')
        self.refused('disabled')
        self.config()
        write(self.script, 'exit 0\n', 0o700)
        self.refused('inputs')
        self.config()
        self.path.chmod(0o644)
        self.refused('accessible')
        self.assertFalse(self.state.exists())

    def test_failure_is_reported_once(self):
        write(self.script, 'exit 3\n', 0o700)
        self.config()
        self.assertEqual(self.claim(), 1)
        self.refused('already has a run')
        self.assertEqual(self.query(), [('failed', 'Exit status 3')])

    def test_busy_is_not_success(self):
        with self.busy():
            self.refused('lock')
        self.assertFalse(self.out.exists())
        self.assertFalse((self.state / 'runs.sqlite3').exists())

    def test_real_clock_is_rechecked_before_launch(self):
        # Adapter check, tick check, then the existing recheck after the claim.
        times = [NOW, NOW, SLOT + timedelta(minutes=16)]
        with patch.object(ls, 'utcnow', lambda: times.pop(0)):
            self.assertEqual(self.claim(now=None), 1)
        self.assertEqual(times, [])
        self.assertFalse(self.out.exists())
        self.assertEqual(self.query(), [('failed', ls.LATE)])

    def test_real_clock_is_rechecked_after_copy_is_prepared(self):
        times = [NOW, NOW, NOW, SLOT + timedelta(minutes=16)]
        with patch.object(ls, 'utcnow', lambda: times.pop(0)), \
                patch.object(ls.subprocess, 'Popen', side_effect=AssertionError('must not launch')) as popen:
            self.assertEqual(self.claim(now=None), 1)
        popen.assert_not_called()
        self.assertEqual(times, [])
        self.assertEqual(self.query(), [('failed', ls.LATE)])
        self.assertEqual(self.leftovers(), ['runner.lock'])

    def test_command_exit_statuses(self):
        with patch.object(ls, 'utcnow', lambda: NOW):
            self.assertEqual(self.cli(), (0, 'claimed-workload: succeeded\n'))
            code, text = self.cli()
        self.assertEqual(code, cw.NOT_RUN)
        self.assertIn('not run', text)
        self.assertNotIn(str(self.root), text)


class PackageTests(unittest.TestCase):
    @unittest.skipUnless(STAGER.is_file(), 'requires the Workspace source tree')
    def test_stage_tool_lists_every_engine_module(self):
        names = runpy.run_path(str(STAGER))
        listed = [*names['MODULES'], *names['ADDED_MODULES']]
        self.assertEqual(sorted(listed), sorted(path.stem for path in Path(engine.__file__).parent.glob('*.py')))


if __name__ == '__main__':
    unittest.main()

"""Offline integration with Freehand 0.2.0; mock auth and transport, not body construction."""
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from urllib.error import HTTPError
from unittest.mock import patch
import schedule_ask

try:
    import freehand
except ImportError:
    freehand = None


@unittest.skipUnless(getattr(freehand, '__version__', None) == '0.2.0', 'Requires Freehand 0.2.0')
class AskTests(unittest.TestCase):
    def setUp(self):
        self.packet = json.dumps(dict(instruction='Explain.', model='gpt-6-astra', text='Evidence and question.')).encode()
        self.auth = self.enterContext(patch('freehand.runtime.agent.Agent.credentials', return_value=('fake', 'chatgpt')))
        self.opener = self.enterContext(patch('freehand.runtime.providers._abortable_opener'))
        self.enterContext(patch('freehand.runtime.calltrace.Trace.request', side_effect=AssertionError))
        self.enterContext(patch('freehand.runtime.agent.Agent.run_turn', side_effect=AssertionError))

    def mock_response(self):
        self.post = self.enterContext(patch('freehand.runtime.providers._post'))
        self.post.return_value = dict(status='completed', output=[dict(type='message', role='assistant',
                                      content=[dict(type='output_text', text='Only an observation.')])])

    def test_orphaned_before_startup_does_not_authenticate(self):
        with self.assertRaises(SystemExit):
            schedule_ask.ask(self.packet, os.getpid())
        self.auth.assert_not_called()
        self.opener.assert_not_called()

    def test_parent_loss_during_credentials_prevents_provider_call(self):
        parent = 8123
        with patch('schedule_ask.os.getppid', return_value=parent) as current:
            def lose_parent():
                current.return_value = 1
                return 'fake', 'chatgpt'

            self.auth.side_effect = lose_parent
            with self.assertRaises(SystemExit):
                schedule_ask.ask(self.packet, parent)
        self.auth.assert_called_once()
        self.opener.assert_not_called()

    def test_parent_loss_during_request_construction_prevents_http(self):
        from freehand.runtime.providers import Responses
        original = Responses.body
        with patch('schedule_ask.os.getppid', return_value=8123) as current:
            def build_then_lose_parent(*args):
                body = original(*args)
                current.return_value = 1
                return body

            with patch.object(Responses, 'body', build_then_lose_parent):
                with self.assertRaises(SystemExit):
                    schedule_ask.ask(self.packet, 8123)
        self.opener.assert_not_called()

    def test_watchdog_exits_during_blocked_credentials(self):
        # Simulate reparenting in a disposable child. TERM is masked until
        # credentials returns, so only the watchdog can stop this wait early.
        stub = """
import os, sys, time
from freehand.runtime import agent, providers

def credentials(self):
    print('waiting', file=sys.stderr)
    os.getppid = lambda: 1
    time.sleep(8)
    print('returned', file=sys.stderr)
    raise AssertionError

agent.Agent.credentials = credentials
"""
        source = Path(schedule_ask.__file__).read_text()
        with tempfile.TemporaryDirectory() as root:
            child = subprocess.run([sys.executable, '-IB', '-c', stub + source, str(os.getpid())],
                                   env=dict(os.environ, TMPDIR=root, FREEHAND_HOME=root),
                                   input=self.packet, capture_output=True, timeout=5)
        self.assertEqual(child.returncode, 1)
        self.assertEqual(child.stdout, b'')
        self.assertEqual(child.stderr.strip(), b'waiting')

    def test_helper_deadline_does_not_depend_on_workspace(self):
        # Keep stdin open so the child cannot reach auth. Shorten only the alarm.
        stub = """
import signal
arm = signal.alarm
def short_alarm(seconds):
    assert seconds == 95
    return arm(1)
signal.alarm = short_alarm
"""
        source = Path(schedule_ask.__file__).read_text()
        with subprocess.Popen([sys.executable, '-IB', '-c', stub + source, str(os.getpid())],
                              stdin=subprocess.PIPE) as child:
            try:
                self.assertEqual(child.wait(timeout=5), -signal.SIGALRM)
            finally:
                if child.poll() is None:
                    child.kill()

    def test_transport_failure_does_not_retry(self):
        request = self.opener.return_value.open
        request.side_effect = OSError('offline')
        with self.assertRaises(OSError):
            schedule_ask.ask(self.packet, os.getppid())
        self.assertEqual(request.call_count, 1)

    def test_http_failures_do_not_retry(self):
        from freehand.runtime.providers import HTTPStatusError
        request = self.opener.return_value.open
        for status in (401, 429, 503):
            with self.subTest(status=status):
                request.reset_mock()
                request.side_effect = HTTPError('https://example.invalid', status, 'offline', {}, io.BytesIO(b'{}'))
                with self.assertRaises(HTTPStatusError) as error:
                    schedule_ask.ask(self.packet, os.getppid())
                self.assertEqual(error.exception.status, status)
                self.assertEqual(request.call_count, 1)

    def test_term_during_credentials_prevents_send(self):
        # Exercise the real entry point in a child, never signal the test runner.
        stub = """
import os, signal, sys
from freehand.runtime import agent, providers

def credentials(self):
    os.kill(os.getpid(), signal.SIGTERM)
    print('auth finished', file=sys.stderr)
    return 'fake', 'chatgpt'

def unexpected(*args):
    print('sent', file=sys.stderr)
    raise AssertionError

agent.Agent.credentials = credentials
providers.Responses.send = unexpected
"""
        source = Path(schedule_ask.__file__).read_text()
        child = subprocess.run([sys.executable, '-IB', '-c', stub + source, str(os.getpid())],
                               input=self.packet, capture_output=True, timeout=10)
        self.assertEqual(child.returncode, 1)
        self.assertEqual(child.stdout, b'')
        self.assertEqual(child.stderr.strip(), b'auth finished')

    def test_reviewed_text_only(self):
        self.mock_response()
        self.assertEqual(schedule_ask.ask(self.packet, os.getppid()), 'Only an observation.')
        self.assertEqual(self.post.call_count, 1)
        _, url, _, body, _ = self.post.call_args.args
        self.assertEqual(url, 'https://api.openai.com/v1/responses')
        self.assertEqual(body['tools'], [])
        self.assertEqual(body['instructions'], 'Explain.')
        self.assertEqual(body['input'], [dict(type='message', role='user', content=[dict(type='input_text', text='Evidence and question.')])])
        self.assertFalse(body['store'])

    def test_no_scripts(self):
        self.mock_response()
        self.post.return_value['output'].append({'type': 'function_call'})
        with self.assertRaises(ValueError):
            schedule_ask.ask(self.packet, os.getppid())
        self.assertEqual(self.post.call_count, 1)

    def test_no_fallback(self):
        self.mock_response()
        self.auth.return_value = 'fake', 'api_key'
        with self.assertRaises(ValueError):
            schedule_ask.ask(self.packet, os.getppid())
        self.post.assert_not_called()

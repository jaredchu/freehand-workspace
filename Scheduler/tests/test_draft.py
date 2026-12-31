import hashlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from freehand_scheduler import config, draft
from freehand_scheduler.__main__ import read_prompt


class PreviewDraftTests(unittest.TestCase):
    agent = '''timezone = "Asia/Ho_Chi_Minh"
catch_up_minutes = 75
[[jobs]]
id = "notes"
enabled = false
at = "08:30"
weekdays = ["thu", "sat"]
timeout_seconds = 300
mode = "agent"
working_directory = "."
prompt_file = "prompt.md"
model = "sample-v1"
effort = "low"
read_files = ["README.md"]
'''
    script = '''timezone = "America/New_York"
grace_minutes = 60
id = "ping"
enabled = false
at = "02:30"
weekdays = ["sun"]
timeout_seconds = 43200
allow_script = false
script = "/__workspace_sample__/Harbor/Samples/ping.sh"
sha256 = "53eb85bfca89a7c3926e950a01e2e859ed8e4c6794c10a9b6a581c614c0775ba"
'''
    text = 'echo "Demo: ping"\n'

    def request(self, toml, content='Tóm tắt **ghi chú**'):
        return dict(toml=toml, project='Harbor', content=content, clock=1778551203)

    def test_agent_matches_engine_file_reader_in_disposable_fixture(self):
        sample = self.request(self.agent)
        result = draft.validate(sample)
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / 'sample.toml'
            cfg.write_text(sample['toml'])
            (Path(tmp) / 'prompt.md').write_text(sample['content'])
            with patch('shutil.which', return_value=None):
                parsed = config.read_config(cfg)
            job, = parsed.jobs
            self.assertFalse(job.enabled)
            self.assertEqual(job.mode, 'agent')
            self.assertEqual(result['zone'], parsed.zone.key)
            self.assertEqual(result['grace'], parsed.catch_up.total_seconds() / 60)
            self.assertEqual(result['reads'], list(job.read_files))
            self.assertEqual(result['digest'], hashlib.sha256(read_prompt(parsed, job).encode()).hexdigest())
            self.assertFalse(parsed.state_directory.exists())

    def test_validation_does_not_open_job_files_or_invoke_commands(self):
        with patch('shutil.which', side_effect=AssertionError), patch('os.open', side_effect=AssertionError), \
                patch('pathlib.Path.open', side_effect=AssertionError), patch('subprocess.Popen', side_effect=AssertionError):
            for sample in (self.request(self.agent), self.request(self.script, self.text)):
                result = draft.validate(sample)
                self.assertFalse(result['enabled'])
                self.assertEqual(len(result['slots']), 3)
                self.assertNotIn('content', result)
            self.assertFalse(result['allowScript'])

    def test_agent_rejects_extra_access_global_overrides_and_second_job(self):
        for invalid in (self.agent + 'write_files = ["context.md"]', self.agent + 'memory = true',
                        self.agent + 'skills = ["reader"]', self.agent.replace('README.md', 'private.md'),
                        self.agent.replace('false', 'true'), self.agent.replace('"agent"', '"native"'),
                        self.agent.replace('"."', '"/"'), self.agent.replace('prompt.md', '../other.md'),
                        self.agent.replace('75', '1441'), self.agent + '[[jobs]]\nid = "second"',
                        'state_directory = "/tmp"\n' + self.agent, 'freehand = "bin"\n' + self.agent):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                draft.validate(self.request(invalid))

    def test_script_rejects_grants_and_unreviewed_paths_even_with_correct_digest(self):
        for invalid in (self.script.replace('false', 'true'), self.script.replace('allow_script = false', 'allow_script = true'),
                        self.script.replace('60', '61'), self.script.replace('43200', '43201'),
                        self.script.replace('53eb', '03eb'), self.script + 'arguments = ["--force"]',
                        self.script.replace('Harbor', 'Orchard'), self.script.replace('ping.sh', 'other.sh')):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                draft.validate(self.request(invalid, self.text))
        with self.assertRaises(ValueError):
            draft.validate(self.request(self.script, 'different'))

    def test_prompt_must_already_match_effective_engine_text(self):
        for content in ('', ' leading', 'note\r\nmore', 'note\n', 'x' * 65537):
            with self.assertRaises(ValueError):
                draft.validate(self.request(self.agent, content))

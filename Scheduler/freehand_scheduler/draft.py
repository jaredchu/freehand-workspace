"""Preview-only TOML round trip. Never open a job path, discover an executable or run a job."""
import hashlib
import json
import sys
import tomllib
from datetime import UTC, datetime
from pathlib import Path

from . import config, local_script
from .__main__ import decode_prompt
from .config import WEEKDAYS, require

ROOT = Path('/__workspace_sample__')  # virtual only
PROJECTS = ('Harbor', 'Orchard')
DOCUMENTS = ('README.md', 'context.md')
SCRIPTS = ('catalog', 'ping', 'mirror', 'scan', 'sync')
ZONES = ('Asia/Ho_Chi_Minh', 'Etc/UTC', 'Asia/Tokyo', 'Asia/Kolkata', 'Europe/London',
         'Europe/Berlin', 'America/New_York', 'America/Los_Angeles', 'Australia/Sydney')


def validate(request: dict) -> dict:
    require(set(request) == {'toml', 'project', 'content', 'clock'}, 'Expected a single sample')
    project = request['project']
    require(project in PROJECTS and type(request['clock']) is int, 'Invalid sample context')
    now = datetime.fromtimestamp(request['clock'], UTC)
    payload = request['content'].encode('utf-8')
    raw = request['toml'].encode('utf-8')
    table = tomllib.loads(request['toml'])
    require(table['timezone'] in ZONES, 'Unsupported preview zone')
    path = ROOT / project / 'sample.toml'
    digest = hashlib.sha256(payload).hexdigest()
    if 'jobs' in table:
        require(set(table) == {'timezone', 'catch_up_minutes', 'jobs'} and len(table['jobs']) == 1,
                'Expected one standalone agent')
        entry = table['jobs'][0]
        require(set(entry) == {'id', 'enabled', 'mode', 'at', 'weekdays', 'timeout_seconds', 'working_directory',
                               'prompt_file', 'read_files', 'model', 'effort'} and entry['mode'] == 'agent'
                and entry['working_directory'] == '.' and entry['prompt_file'] == 'prompt.md', 'Unexpected agent inputs')
        parsed = config.parse_config(table, path, preview=True)
        job, = parsed.jobs
        require(not job.enabled and job.mode == 'agent' and job.model and job.effort
                and not (job.allow_user_commands or job.write_files or job.skills or job.memory or job.actions
                         or job.evidence or job.maintenance or job.prompt_sha256)
                and job.working_directory == path.parent and job.prompt_file == path.parent / 'prompt.md'
                and set(job.read_files) <= set(DOCUMENTS), 'Unexpected access')
        require(decode_prompt(payload, job).encode('utf-8') == payload, 'Prompt would change')
        zone, grace = parsed.zone, parsed.catch_up
        details = dict(kind='agent', model=job.model, effort=job.effort, reads=list(job.read_files))
    else:
        job = local_script.parse(raw, path)
        require(not job.enabled and not job.allow_script and not job.arguments and job.sha256 == digest,
                'Unexpected script permissions or digest')
        name = job.script.stem
        require(name in SCRIPTS and str(path.parent / 'Samples' / (name + '.sh')) == table['script']
                and payload == f'echo "Demo: {name}"\n'.encode(), 'Not a sample script')
        zone, grace = job.zone, job.grace
        details = dict(kind='script', script=name, allowScript=job.allow_script)

    calendar = local_script.Entry(job.id, 'draft', zone, job.weekdays, job.at, grace)
    slots = []
    for _ in range(3):
        now = local_script.next_slot(calendar, now)
        require(now is not None, 'No upcoming slot')
        slots.append(int(now.timestamp()))
    return dict(project=project, id=job.id, enabled=job.enabled, at=job.at.strftime('%H:%M'),
                weekdays=[WEEKDAYS[day] for day in job.weekdays], zone=zone.key,
                grace=int(grace.total_seconds() // 60), timeout=job.timeout_seconds,
                digest=digest, slots=slots, **details)


def main() -> None:
    raw = sys.stdin.buffer.read(16385)
    require(len(raw) <= 16384, 'Input too large')
    print(json.dumps(validate(json.loads(raw))))

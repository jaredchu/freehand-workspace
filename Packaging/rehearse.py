"""Offline handoff rehearsal: two engines, no registration, shared disposable ledgers."""
import argparse
import ast
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing
from datetime import UTC, datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from stage_preview import MODULES, PYTHON, ROOT, VERSION

BASE = 'ac1b814e27483dc87d17b214afcd2690f5fc023e'  # v0.5.2


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def legacy(repo, directory):
    # Only the known release modules. Do not run a checkout, installer or its hooks.
    package = directory / 'freehand_scheduler'
    package.mkdir(parents=True)
    for name in MODULES:
        if name in ('events', 'health'):
            continue
        relative = f'freehand_scheduler/{name}.py'
        data = subprocess.check_output(['/usr/bin/git', '--no-replace-objects', '-C', repo,
                                        'cat-file', 'blob', f'{BASE}:{relative}'])
        (directory / relative).write_bytes(data)
    (directory / '__main__.py').write_text('from freehand_scheduler.__main__ import main\nraise SystemExit(main())\n')


def run(home, engine, *args, expected=0):
    env = {'HOME': str(home), 'FREEHAND_HOME': str(home / 'profile'), 'PATH': '/usr/bin:/bin',
           'TMPDIR': str(home), 'LC_CTYPE': 'UTF-8'}
    proc = subprocess.run([PYTHON, '-ISB', engine, *args], env=env, cwd=home,
                          capture_output=True, timeout=20, stdin=subprocess.DEVNULL)
    require(proc.returncode == expected, f'Unexpected CLI status {proc.returncode}: {proc.stderr[:300]!r}')


def rows(db, table):
    with closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as conn:
        require(conn.execute('PRAGMA integrity_check').fetchall() == [('ok',)], 'Ledger integrity')
        return conn.execute(f'SELECT * FROM {table} ORDER BY rowid').fetchall()


def script(home, first, second, code, *, new_first):
    home.mkdir()
    marker = home / 'dispatches'
    payload = home / 'job.sh'
    payload.write_text(f'echo "$SCHEDULED_SLOT" >> "$1"\nexit {code}\n')
    now = datetime.now(UTC)
    previous = now - timedelta(minutes=2)
    config = home / 'script.toml'
    config.write_text(f'''id = "verify"
enabled = true
allow_script = true
script = {json.dumps(str(payload))}
arguments = [{json.dumps(str(marker))}]
sha256 = "{hashlib.sha256(payload.read_bytes()).hexdigest()}"
timezone = "UTC"
weekdays = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
at = "{previous:%H:%M}"
grace_minutes = 10
timeout_seconds = 5
''')
    db = home / '.local-script-state/verify/runs.sqlite3'
    run(home, first, 'script-tick', config, expected=int(code != 0))
    initial = rows(db, 'runs')
    require(len(initial) == 1 and initial[0][5] == ('failed' if code else 'succeeded'), 'Wrong outcome')
    events = rows(db, 'run_events') if new_first else []
    if new_first:
        require([r[4] for r in events] == ['scriptVerified', 'scriptSpawned'], 'Missing milestones')
    for engine in (second, first):
        run(home, engine, 'script-tick', config)
        require(marker.read_text().splitlines() == [initial[0][1]], 'Script replay')
        require(rows(db, 'runs') == initial, 'Changed ledger')
        if new_first:
            require(rows(db, 'run_events') == events, 'Lost events')

    # A new slot in the same ledger must still work after changing engines.
    config.write_text(config.read_text().replace(f'at = "{previous:%H:%M}"', f'at = "{now:%H:%M}"'))
    run(home, second, 'script-tick', config, expected=int(code != 0))
    updated = rows(db, 'runs')
    require(len(updated) == 2 and updated[:1] == initial and updated[1][5] == initial[0][5], 'Handoff write')
    run(home, first, 'script-tick', config)
    require(marker.read_text().splitlines() == [r[1] for r in updated], 'Second slot replay')
    require(rows(db, 'runs') == updated, 'Second handoff ledger changed')
    milestones = rows(db, 'run_events')
    preview_slot = updated[0 if new_first else 1][1]
    require([(r[1], r[4]) for r in milestones] == [(preview_slot, 'scriptVerified'),
                                                 (preview_slot, 'scriptSpawned')], 'Event continuity')


def agent(home, current, old):
    # Use the same synthetic ACP peer as the unit tests; never discover a provider.
    tree = ast.parse((ROOT / 'Scheduler/tests/test_scheduler.py').read_text())
    fake = next(ast.literal_eval(node.value) for node in tree.body if isinstance(node, ast.Assign)
                and isinstance(node.targets[0], ast.Name) and node.targets[0].id == 'FAKE_AGENT')
    peer = home / 'fixture-agent'
    peer.write_text(f'#!{PYTHON} -ISB\n' + fake)
    peer.chmod(0o700)
    (home / 'profile').mkdir()
    (home / 'prompt.md').write_text('Summarize the sample.')
    config = home / 'jobs.toml'
    config.write_text(f'''timezone = "UTC"
freehand = "fixture-agent"
[[jobs]]
id = "sample"
at = "{datetime.now(UTC):%H:%M}"
prompt_file = "prompt.md"
enabled = true
''')
    db = home / '.freehand-scheduler/runs.sqlite3'
    run(home, current, '--config', config, 'tick')
    initial = rows(db, 'runs')
    require(len(initial) == 1 and initial[0][5:7] == ('succeeded', 'fixture-session'), 'ACP fixture')
    owners = rows(db, 'run_owners')
    require(len(owners) == 1, 'Missing scheduled owner')
    run(home, old, '--config', config, 'tick')
    require(rows(db, 'runs') == initial, 'Scheduled replay')
    run(home, old, '--config', config, 'run', 'sample')
    manual = rows(db, 'runs')
    require(len(manual) == 2 and manual[1][2] == 'manual' and manual[1][5] == 'succeeded', 'Legacy write')
    run(home, current, '--config', config, 'tick')
    require(rows(db, 'runs') == manual and rows(db, 'run_owners') == owners, 'History changed')


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path, help='Trusted staged preview')
    parser.add_argument('legacy_repo', type=Path, help='Trusted Scheduler Git checkout with 0.5.2 objects')
    options = parser.parse_args()
    app = options.app.resolve(strict=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', app], check=True)
    engine = app / 'Contents/Resources/Scheduler'
    for name in MODULES:
        rel = f'freehand_scheduler/{name}.py'
        require((ROOT / 'Scheduler' / rel).read_bytes() == (engine / rel).read_bytes(), 'Different engine')
    with tempfile.TemporaryDirectory(prefix='handoff-') as directory:
        root = Path(directory).resolve()
        previous = root / '0.5.2'
        legacy(options.legacy_repo.resolve(strict=True), previous)
        for code in (0, 23):
            script(root / f'upgrade-{code}', previous, engine, code, new_first=False)
            script(root / f'rollback-{code}', engine, previous, code, new_first=True)
        agent(root, engine, previous)
    print(f'0.5.2 ↔ {VERSION}: 4 two-slot Bash handoffs, fake ACP and legacy manual write passed')

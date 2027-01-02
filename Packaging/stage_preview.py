"""Stage a local macOS test app in a NEW private directory. Never install or launch it."""
import argparse
import hashlib
import os
import plistlib
import re
import stat
import subprocess
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION = '0.5.2+workspace.2'
IDENTIFIER = 'com.jaredchu.FreehandWorkspace.SchedulerPreview'
APP = 'Freehand Workspace Preview.app'
HELPER = 'freehand-schedule-helper'
RUNNER = 'freehand-script-scheduler'
BRIDGE = 'FreehandWorkspace_ScheduleBridge.bundle'
PYTHON = Path('/opt/homebrew/opt/python@3.14/bin/python3.14')
MODULES = ('__init__', '__main__', 'acp', 'agent', 'config', 'draft', 'events', 'evidence',
           'health', 'local_script', 'maintenance', 'reader', 'updates', 'workspace')
# Preview only. rehearse.py uses MODULES to rebuild the historic release, so keep these apart.
ADDED_MODULES = ('claimed_workload', 'claimed_report', 'workspace_dispatch')


def copy(source, target, executable=False):
    info = source.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError(f'Expected single regular file: {source.name}')
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(source.read_bytes())
    target.chmod(0o700 if executable else 0o600)


def stage(scratch: Path, output: Path) -> Path:
    if not output.is_absolute() or output.parent.resolve(strict=True) != output.parent:
        raise ValueError('Use a new absolute path under an existing canonical private directory')
    parent = output.parent.stat()
    if parent.st_uid != os.getuid() or parent.st_mode & 0o077:
        raise ValueError('Use a private parent owned by the current account')
    subprocess.run([PYTHON, '-ISB', '-c', 'import sqlite3, sys; sys.exit(not hasattr(sqlite3.Connection, "deserialize"))'],
                   check=True)
    source = ROOT / 'Scheduler'
    if tomllib.loads((source / 'pyproject.toml').read_text())['project']['version'] != VERSION:
        raise ValueError('Recheck the supported reader and engine version')
    release = scratch.resolve(strict=True) / 'release'
    reader = release / BRIDGE / 'Contents/Resources/schedule_snapshot.py'
    if not reader.exists():
        reader = release / BRIDGE / reader.name
    if reader.read_bytes() != (ROOT / 'Tools/schedule_snapshot.py').read_bytes():
        raise ValueError('Stale bridge, rebuild first')
    # Reject builds that predate Preview support or pin another exporter. These
    # markers are a stale-build check, not proof of source identity or trust.
    executable = (release / 'freehand-workspace').read_bytes()
    digest = hashlib.sha256(reader.read_bytes()).hexdigest().encode()
    if (IDENTIFIER.encode() not in executable or digest not in executable
            or b'freehand_scheduler.draft' not in executable):
        raise ValueError('Missing Preview support or wrong exporter digest; rebuild from clean source')
    if (b'com.jaredchu.FreehandWorkspace.DailyScriptPilot' not in executable
            or b'freehand-script-scheduler agent-plist STATE LABEL' not in (release / RUNNER).read_bytes()):
        raise ValueError('Missing daily script support or runner, rebuild all release products')
    ask = reader.with_name('schedule_ask.py')
    if (ask.read_bytes() != (ROOT / 'Tools/schedule_ask.py').read_bytes()
            or hashlib.sha256(ask.read_bytes()).hexdigest().encode() not in executable):
        raise ValueError('Stale Ask bridge, rebuild first')
    # Never merge with or replace an existing tree. Partial failures stay private.
    output.mkdir(mode=0o700)
    app = output / APP
    contents = app / 'Contents'
    resources = contents / 'Resources'
    engine = resources / 'Scheduler'
    copy(release / 'freehand-workspace', contents / 'MacOS/freehand-workspace', True)
    # Trusted, single-architecture Release build. Pin the final signed code directory,
    # not the temporary linker signature. Ad hoc signing does not attest a publisher.
    helper = contents / 'Helpers' / HELPER
    copy(release / HELPER, helper, True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', '--options', 'runtime',
                    '--identifier', IDENTIFIER + '.ScheduleHelper', helper], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', helper], check=True)
    details = subprocess.run(['/usr/bin/codesign', '-dv', '--verbose=4', helper], check=True, capture_output=True)
    hashes = re.findall(rb'^CDHash=([a-f0-9]{40})$', details.stderr, re.MULTILINE)
    if len(hashes) != 1:
        raise ValueError('Expected one Preview helper code directory hash')
    # The app checks this identifier before use. launchd later starts the runner by path.
    runner = contents / 'Helpers' / RUNNER
    copy(release / RUNNER, runner, True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', '--options', 'runtime',
                    '--identifier', IDENTIFIER + '.ScriptScheduler', runner], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', runner], check=True)
    copy(reader, resources / BRIDGE / 'schedule_snapshot.py')
    copy(ask, resources / BRIDGE / ask.name)
    for module in (*MODULES, *ADDED_MODULES):
        rel = Path('freehand_scheduler') / (module + '.py')
        copy(source / rel, engine / rel)
    (engine / '__main__.py').write_text(
        'from freehand_scheduler.workspace_dispatch import main\nraise SystemExit(main())\n')
    metadata = engine / f'freehand_scheduler-{VERSION}.dist-info'
    metadata.mkdir()
    (metadata / 'METADATA').write_text(f'Metadata-Version: 2.1\nName: freehand-scheduler\nVersion: {VERSION}\n\n')
    copy(source / 'LICENSE', engine / 'LICENSE')
    copy(ROOT / 'LICENSE', resources / 'LICENSE')
    copy(ROOT / 'docs/kitty-adwaita-LICENSE.txt', resources / 'kitty-adwaita-LICENSE.txt')
    for dep in ('SwiftTerm', 'swift-argument-parser', 'swift-png', 'h'):
        notice = 'LICENSE.txt' if dep == 'swift-argument-parser' else 'LICENSE'
        copy(scratch / 'checkouts' / dep / notice, resources / f'{dep}-LICENSE')
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': IDENTIFIER, 'CFBundleName': app.stem, 'CFBundlePackageType': 'APPL',
        'CFBundleExecutable': 'freehand-workspace', 'CFBundleVersion': '1',
        'CFBundleShortVersionString': '0.0.1', 'LSMinimumSystemVersion': '14.0',
        'NSHighResolutionCapable': True,
        'ScheduleHelperCDHash': bytes.fromhex(hashes[0].decode('ascii')),
    }))
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none', app], check=True)
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True)
    return app


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scratch', type=Path, help='Trusted SwiftPM scratch directory after a clean Release build')
    parser.add_argument('output', type=Path, help='New staging directory, NOT an install destination')
    args = parser.parse_args()
    print(stage(args.scratch, args.output))

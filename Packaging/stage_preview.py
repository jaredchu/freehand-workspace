"""Stage a local macOS test app in a NEW private directory. Never install or launch it."""
import argparse
import hashlib
import os
import plistlib
import re
import stat
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IDENTIFIER = 'com.jaredchu.FreehandWorkspace.SchedulerPreview'
APP = 'Freehand Workspace Preview.app'
HELPER = 'freehand-schedule-helper'
RUNNER = 'freehand-script-scheduler'
BRIDGE = 'FreehandWorkspace_ScheduleBridge.bundle'
MODULES = ('__init__', 'config', 'draft')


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
    source = ROOT / 'Scheduler'
    release = scratch.resolve(strict=True) / 'release'
    ask = release / BRIDGE / 'Contents/Resources/schedule_ask.py'
    if not ask.exists():
        ask = release / BRIDGE / ask.name
    executable = (release / 'freehand-workspace').read_bytes()
    if (IDENTIFIER.encode() not in executable or b'ScheduleDemoValidator' not in executable
            or b'freehand_scheduler.draft' not in executable):
        raise ValueError('Missing Preview support or demo validator; rebuild from clean source')
    if (b'com.jaredchu.FreehandWorkspace.DailyScriptPilot' not in executable
            or b'freehand-script-scheduler agent-plist STATE LABEL' not in (release / RUNNER).read_bytes()):
        raise ValueError('Missing daily script support or runner, rebuild all release products')
    if (ask.read_bytes() != (ROOT / 'Tools/schedule_ask.py').read_bytes()
            or hashlib.sha256(ask.read_bytes()).hexdigest().encode() not in executable):
        raise ValueError('Stale Ask bridge, rebuild first')
    # Never merge with or replace an existing tree. Partial failures stay private.
    output.mkdir(mode=0o700)
    app = output / APP
    contents = app / 'Contents'
    resources = contents / 'Resources'
    engine = resources / 'ScheduleDemoValidator'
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
    copy(ask, resources / BRIDGE / ask.name)
    for module in MODULES:
        rel = Path('freehand_scheduler') / (module + '.py')
        copy(source / rel, engine / rel)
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

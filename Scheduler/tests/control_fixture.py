"""Test-only Swift ↔ Python exchange. No supplied path, executable or real service."""
import contextlib
import io
import json
import plistlib
import subprocess
import sys
import tempfile
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import patch

if __name__ == "__main__":
    # Run with -ISB, importing only this checkout and the standard library.
    sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parents[1])]

from freehand_scheduler import local_script as ls
from test_local_script import ALL_DAYS, FakeLaunchd, digest, write


@contextlib.contextmanager
def fixture(ident):
    """Create one private registration. Model an aliased script or a ledgerless timer."""
    slot = {"catalog": "07:30", "snapshot": "06:00"}[ident]
    script = ident == "catalog"
    label = ls.LABEL_PREFIX + ("catalog-alias" if script else ident)
    with tempfile.TemporaryDirectory() as root, contextlib.ExitStack() as stack:
        home = Path(root).resolve()
        stack.enter_context(patch.object(Path, "home", return_value=home))
        stack.enter_context(patch.object(subprocess, "Popen", side_effect=AssertionError("No processes")))
        ls.agents_directory().mkdir(parents=True)
        ls.registry_path().parent.mkdir(parents=True, mode=0o700)
        common = f'id = "{ident}"\ntimezone = "Asia/Ho_Chi_Minh"\nat = "{slot}"\n{ALL_DAYS}'
        arguments = ["/fictional/timer"]
        if script:
            job = write(home / "job.sh", "exit 99\n")
            config = write(home / "script.toml", common + 'enabled = true\nallow_script = true\n'
                           f'script = "{job}"\nsha256 = "{digest(job)}"\ngrace_minutes = 10\ntimeout_seconds = 60\n')
            arguments += ["script-tick", str(config)]
            extra = ('kind = "script"\nlabel_suffix = "catalog-alias"\n'
                     f'config = "{config}"\nconfig_sha256 = "{digest(config)}"\n')
        else:
            extra = f'kind = "local-timer"\nreport_directory = "{home}"\n'
        plist = write(ls.agents_directory() / f"{label}.plist", plistlib.dumps({
            "Label": label, "StartInterval": 60, "RunAtLoad": True, "ProgramArguments": arguments}))
        write(ls.registry_path(), '[[timers]]\n' + common + extra +
              f'catch_up_minutes = 10\nplist_sha256 = "{digest(plist)}"\n')
        fake = FakeLaunchd(plist, label=label, loaded=script, disabled=not script)
        clock = stack.enter_context(patch.object(ls, "utcnow", return_value=datetime(2026, 5, 12, 2, 0, 3, tzinfo=UTC)))
        stack.enter_context(patch.object(ls, "domain", return_value="gui/501"))
        stack.enter_context(patch.object(ls, "launchctl", fake))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
        yield fake, clock


def exchange(request):
    ident = request['job']
    with fixture(ident) as (fake, _):
        # Each review has a disposable service in the sample's starting state.
        fake.loaded = request['action'] == 'pause'
        fake.disabled = not fake.loaded
        confirm = ls.review_change(ident, request['action'])

        def send(outcome, observed=None):
            print(json.dumps({'id': request['id'], 'outcome': outcome, 'commands': fake.mutations(),
                              'loaded': observed.loaded if observed else None,
                              'disabled': observed.disabled if observed else None}), file=sys.__stdout__, flush=True)

        send('ready')
        line = sys.stdin.readline()
        if not line:
            return  # View closed or review expired.
        message = json.loads(line)
        if message.get('confirm') != request or not request['id']:
            send('cancelled')
            return
        scenario = message['scenario']
        if scenario == 'busy':
            fake.running = True
        elif scenario == 'partial':
            fake.bootstrap_works = False
            # A newly busy runner also prevents the second step of a pause.
            def dispatch(*args):
                reply = fake(*args)
                if args[0] == 'disable':
                    fake.running = True
                return reply
            ls.launchctl = dispatch  # restored by fixture's patch on exit
        elif scenario not in ('normal', 'lost', 'disconnect'):
            raise ValueError('Unexpected scenario')
        result = confirm()
        if scenario == 'disconnect':
            return  # EOF after dispatch, no final reply or further observations.
        send('missing' if scenario == 'lost' else result.outcome,
             None if scenario == 'lost' else result.observed)
        # Only fresh, read-only checks of this same service can follow confirmation.
        for line in sys.stdin:
            if json.loads(line) != {'read': request['id']}:
                return
            state = ls.probe(ls.checked_entry(ident), reviewed=True)
            if state.running is False and (state.loaded is False or state.path_ok is True):
                send('current', state)
            else:
                send('unavailable')


if __name__ == '__main__':
    exchange(json.loads(sys.stdin.readline()))

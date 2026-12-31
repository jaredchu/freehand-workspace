"""One reviewed text request via the local Freehand runtime. No agent loop."""
import json
import os
import signal
import sys
import tempfile
import threading
import time
from pathlib import Path

MODEL = 'gpt-6-astra'


def check_parent(parent):
    # Workspace supplies its own PID: we may already be orphaned at startup.
    if parent <= 1 or os.getppid() != parent:
        raise SystemExit(1)


def watch_parent(parent):
    # The app cannot cancel a blocked helper after a crash. Allow the same
    # short credential/cleanup grace as Swift, then exit even if TERM is masked.
    while os.getppid() == parent:
        time.sleep(0.25)
    os.kill(os.getpid(), signal.SIGTERM)
    time.sleep(0.5)
    os._exit(1)


def ask(data, parent):
    check_parent(parent)
    if len(data) > 16384:
        raise ValueError
    payload = json.loads(data)
    instruction, text = payload['instruction'], payload['text']
    if not all(isinstance(x, str) and x.strip() for x in (instruction, text)) or payload['model'] != MODEL:
        raise ValueError
    import freehand
    if freehand.__version__ != '0.2.0':
        raise ValueError
    from freehand.runtime.agent import Agent
    from freehand.runtime.compaction import SummaryRequest

    class Investigation(Agent):
        # Freehand's normal sending hook writes a full trace. Validate instead.
        def sending(self, body, key, cache_points=None):
            check_parent(parent)
            if (key != 'input' or body['tools'] != [] or body['model'] != MODEL or body['store'] is not False
                    or body['instructions'] != instruction or body[key] != expected):
                raise ValueError

        def _on_stream(self, kind, data):
            pass  # No streamed notes or journal, only the complete final response.

    with tempfile.TemporaryDirectory(prefix='schedule-ask-') as root:
        agent = Investigation(Path(root) / 'request')
        if agent.provider.name != 'openai-responses' or agent.provider.api_base != 'https://api.openai.com/v1':
            raise ValueError
        agent.cfg.update(model=MODEL, api_base=agent.provider.api_base, auth='chatgpt', reasoning_effort='low',
                         prompt_cache_key=False, parallel_tool_calls=False)
        request = SummaryRequest(agent)
        request.prompt = instruction
        expected = [agent.provider.user([{'type': 'input_text', 'text': text}])]
        request.items = expected
        if request.tools != []:
            raise ValueError
        # Let a short credential update complete atomically before unwinding on
        # cancellation. A pending TERM is delivered before the provider call.
        mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
        try:
            check_parent(parent)
            token, kind = agent.credentials()
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        if not token or kind != 'chatgpt':
            raise ValueError
        check_parent(parent)
        response = agent.provider.send(request, token, kind)
        check_parent(parent)
        if response['status'] != 'completed' or any(item['type'] not in ('message', 'reasoning')
                                                   for item in response['output']):
            raise ValueError
        _, calls, reply = agent.provider.digest(response, False)
        if calls or not reply.strip() or len(reply.encode()) > 16384:
            raise ValueError
        return reply.strip()


if __name__ == '__main__':
    def stop(*_):
        raise SystemExit(1)

    signal.signal(signal.SIGTERM, stop)
    try:
        parent = int(sys.argv[1])
        check_parent(parent)
        # Last resort, independent of the UI's 90 s timeout and Python threads.
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(95)
        # Only the main thread should receive TERM while updating credentials.
        mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
        try:
            threading.Thread(target=watch_parent, args=(parent,), daemon=True).start()
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        reply = ask(sys.stdin.buffer.read(16385), parent)
        check_parent(parent)
        sys.stdout.buffer.write(reply.encode())
    except Exception:
        sys.exit(1)

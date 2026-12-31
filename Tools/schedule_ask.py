"""One reviewed text request via the local Freehand runtime. No agent loop."""
import json
import signal
import sys
import tempfile
from pathlib import Path

MODEL = 'gpt-6-astra'


def ask(data):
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
            token, kind = agent.credentials()
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        if not token or kind != 'chatgpt':
            raise ValueError
        response = agent.provider.send(request, token, kind)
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
        sys.stdout.buffer.write(ask(sys.stdin.buffer.read(16385)).encode())
    except Exception:
        sys.exit(1)

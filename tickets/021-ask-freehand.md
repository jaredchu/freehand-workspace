# FW-021 · Ask Freehand about a pinned scheduler sample

December 31, 2026 · Implemented in source. Offline checks and one approved
synthetic provider trial. No installation, timer changes or permission to
share operational data.

## Try it

In local Schedules, read a sample or opt into Watch. Select a non-draft row
and choose **Ask Freehand**. Evidence stays visible locally without login.
Close and reopen to pick up a different sample; Watch cannot retarget a question.

- **This run** uses the latest scheduled attempt in the pinned snapshot,
  including available milestone times and runner evidence. No run mode for
  receipts, missing history or uninspected schedules. This is not a run picker.
- **Schedule** shows timer and configuration facts, nominal times and up to
  four recent scheduled outcomes, newest start first. One nominal time not in
  this sample is a gap in evidence, not a proven miss. No manual attempts.
  Local timers have receipt metadata only. Success does not prove delivery.
- Each scope keeps its own draft and last eight exchanges in memory until
  closed. **Review** shows the model, instruction, evidence, last same-scope
  question and up to 2,000 bytes of its answer if present, then the new
  question (2,000 UTF-8 bytes maximum). Back returns to editing. Only **Send
  to OpenAI** requests an answer. Closing or stopping cancels the local wait,
  not a disclosure or charge already made. No automatic resend.

## Disclosure and execution boundaries

The local inventory is account-wide, **not** isolated by `FREEHAND_HOME`.
The user must check the selected Freehand profile, provider and permission to
share even anonymized metadata (times, zone, cadence and results can identify
a job). Never paste secrets. User text and quoted replies are not redacted.
No automatic inclusion of job names, session IDs, paths, content, logs, prompts,
raw errors or artifacts. A reply is untrusted plain text, not an action or
record. No retries of jobs, tools, project access or writes to job history.

Both ordinary and Preview builds require a trusted uv Freehand 0.2.0 at
`~/.local/share/uv/tools/freehand-ai/bin/python3` for Send only. The digest-
checked [helper](../Tools/schedule_ask.py) receives JSON over stdin (16 KiB
maximum), not argv. It uses Freehand's ChatGPT login for the active profile
(including ordinary credential refresh), OpenAI `gpt-6-astra` low, no API-key
fallback. Each send uses a fresh temporary request, no persistent Freehand
session, no agent loop or trace. It asks for `store: false`; provider policies
still apply. The app bounds the wait to 90 seconds and the answer to 16 KiB.
On cancellation the helper gets 500 ms to unwind before a forced stop. A slow
credential refresh interrupted by a forced stop could require signing in again;
temporary directories could remain. Freehand 0.2.0 locks refresh and replaces
its local auth file atomically, not the remote token rotation.
Missing runtime, sign-in, invalid response or network errors fail locally with
no raw diagnostics. Inspecting a sample or reviewing text starts no model call.

## Unexpected Workspace exit

Workspace passes its process ID to the helper, separately from the reviewed
text. The helper checks its actual parent at startup, before authentication,
before calling the provider and during request construction. If the parent
has changed, it exits rather than sending. A watchdog checks every 250 ms
while waiting, requests local cancellation on parent loss and allows 500 ms
for cleanup. A separate 95-second alarm bounds helper work from entry-point
setup even without the app's 90-second timeout. Forced exits have the same
cleanup and credential caveats as above.

Parent checks are not atomic with network I/O. A crash after the last check
can still allow the approved request through. Force Quit cannot retract a
request or guarantee quota won't be used. This applies only to the interactive
Ask helper, not to headless scheduled workers.

## Verification

With an isolated profile and the uv Freehand interpreter run
`python -IB -m unittest discover -s Tools -p 'test_schedule_*.py'` (the eleven
Ask tests skip without Freehand 0.2.0). Mock authentication and HTTP;
check the actual request body, no tools, no trace, no fallback and rejection
of a tool response. The fake opener sees only one call for each of HTTP
401, 429 and 503. Recheck the private runtime interface before supporting
another version. [Swift tests](../Tests/FreehandWorkspaceTests/ScheduleAskTests.swift)
cover pinning, receipt-only jobs, history bounds, follow-ups, separate drafts
and stdin. On macOS the 16 KiB echo failed with an 8 KiB default socket buffer;
keep explicit sizing until the boundary test passes without it.

A detached Swift task on macOS inherited a blocked SIGTERM: cancelling during
mock credentials still reached the mock provider in 3/3 trials. Ask now starts
with an empty child signal mask and default TERM disposition before the helper
installs its handler. The detached regression failed before the change and
passed after it. The same offline probe made zero provider attempts across
three short and three slow credential waits after the fix. Keep this spawn
setup unless the blocked-mask regression and delayed-login probe both pass
without it. Stop cannot recall an in-flight request.

Local checks passed: Swift tests with synthetic transfer and staged Preview,
Python bridge/provider tests, release build, signed Preview resource comparison,
UTF-8 Swift → Freehand → Swift round trip with network blocked and fake auth
and transport. An isolated SwiftUI host tested review, back, send, response,
scope change, failure and stop with fake data and a fake sender. These UI checks did
not use a live account or installed app.

On macOS, killing a disposable Swift parent before helper entry or during
short and blocked mock credential waits resulted in no mock send. Killing it
while waiting for the mock response stopped the helper locally after one
request. The offline suite also checks the independent alarm with an
accelerated timeout. Recheck these paths if changing the spawn or provider
interface; the app cannot supervise its own children once it exits.

One separately approved live trial used a synthetic script failure, the Swift
sample, review and Send path, and the digest-checked helper from a staged
Preview. The ChatGPT plan reply in Vietnamese correctly distinguished a
23-second attempt, the final recorded script launch and insufficient evidence
for a root cause. This was a standalone Swift harness, not a UI click or an
installed build. No real schedule was read or sent. This one-off trial does
not authorize another live test.

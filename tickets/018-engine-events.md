# FW-018 · Scheduler source and recorded run events

> Historical record. The registered inventory and its reader have been
> retired. The UI and checks below describe the former integration, not
> current instructions. See [native monitoring](../docs/daily-script-scheduler.md#monitor-scripts).

**Current source only.** Workspace now contains the [Python engine](../Scheduler/README.md)
and its offline tests. Independent CLI execution stays possible. No second
service, registration, deployment, changes to active profiles or archive step.
The app still needs the trusted local uv runtime described in [FW-016](016-schedules-view.md#operational-boundary).
At FW-018 the reader accepted 0.5.2 and the exact Workspace source variant
`0.5.2+workspace.1`; opening Workspace does not run or install that variant.
0.5.2 does not produce the new stages. No backfill.

## Watch evidence

[Watch](017-watch-schedules.md) keeps its polling and open-record semantics.
The existing `runs` row supplies start, session presence and finish. New
scheduled attempts optionally add `run_events` in the same ledger. An event
belongs to job ID, full slot, scheduled trigger and exact start timestamp.
Stage and UTC observation time are the only additional data. No input,
response, arguments, paths, tool names, session identifiers or error strings
in the event stream. The existing ledger still holds private material.

- Scripts: digest verified, then Bash spawned. Not a claim about script output.
- ACP jobs: prompt loaded, session recorded, prompt sent, first text and/or
  first accepted tool start in observed order. Text may be preliminary. A
  reported tool start is not proof of execution or completion.
- Manual attempts emit no new events. One entry per stage at most. A busy or
  failed milestone write stops further milestones for the attempt, not a
  retry. The claim and outcome still use their original transactions. Event
  writes add synchronous I/O. Stalled storage after spawn can delay timeout
  enforcement even though elapsed time reduces the remaining wait budget.
  Test delayed commits on target hardware before any migration.
- The read-only viewer accepts only a bounded valid prefix inside the observed
  attempt interval. Unknown or malformed event sets are omitted; a legacy
  session flag can still show without a timestamp. A sample during a write
  may have unknown history. Neither an open record nor the most recent event
  proves current liveness. There is no heartbeat, tool transcript, verified
  delivery or activity percentage here.

## Verification and next gate

Use the [engine tests](../Scheduler/README.md), `python3 -IB -m unittest discover
-s Tools` and `swift test` with isolated profiles. Tested Bash and offline ACP
fixtures, including a failed guard before session creation, duplicate ticks,
failed event storage and invalid or mixed attempt metadata. A local SwiftUI
harness replayed projected fixture rows and showed both Bash milestones and
five ACP milestones. This was not a live production or real-provider run.

Follow-up: [FW-019](019-runner-health.md) adds sampled process evidence
and isolated crash/recovery checks with Workspace closed. Test packaging, rollback and one
owner per timer before any rollout. Keep old installations unchanged.

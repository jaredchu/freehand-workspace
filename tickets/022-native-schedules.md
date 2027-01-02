# FW-022 · Native schedules

**Project decision · December 31, 2026.** Build scheduling in Swift with AI
agents by default and independent scripts. Start from disabled proposals.
Do not port the Python scheduler, adopt its timers, import its registry or
replay its history. Held entries must never be eligible to run.

## Disabled catalog readiness

**January 2, 2027 · Contributor checks.** Complete catalog coverage supersedes
single-script-only testing. Use synthetic scripts, reports and agent plans.
Check the [Native catalog UI](../Sources/FreehandWorkspace/NativeCutover.swift)
with mixed held and eligible entries. Loading must not enable anything.
Verify independent controls and refusal of held, duplicate or ambiguous work.
Exercise ordinary, missed, late and interrupted outcomes without live jobs.

Run `swift test --filter NativeCutoverTests` on macOS using the
[synthetic catalog and fake launchd](../Tests/FreehandWorkspaceTests/NativeCutoverTests.swift).
The fixture supplies source IDs in a separate disabled plan file, not a live
registry. Deriving a stable ID does not register or adopt a timer.

- Recompute migration UUIDs from the supplied source IDs to prevent cross-catalog
  duplication. Preserve input pins, permissions, destination constraints,
  claims and checkpoints. Never silently repin or backfill. A report timeout
  must be explicit and bound to its input; an unknown bound is not consent.
- Verify weekly subsets, per-job late windows, the 12-hour timeout cap and
  exact claimed-slot context. Expect legacy unextended state to remain readable.
  Review caught a compatibility issue: extended plans use a distinct state
  format so older runners cannot reinterpret a weekly plan as daily.
- Follow-up review and 35 runner tests passed. Offline packaged adapter checks
  and staged signature verification are not evidence of live delivery or
  authorization. Keep actual inventories and operational results private.

## Single-owner script pilot

**January 2, 2027 · Initial runner.** The runner targets one trusted Mac
account, not isolation from that account. The initial scope was one daily
foreground script with the UI-independent Swift
[`freehand-script-scheduler`](../docs/daily-script-scheduler.md) CLI. Do not
make execution-key provisioning, XPC peer checks, anti-rollback or signer
custody gates prerequisites for this path. Keep those as experiments and
retain encrypted drafts and the separate Registered reader unchanged.

`enable` saves an exact command and time in a new private state directory.
A wake persists one claim before launching; concurrent or repeated wakes
cannot launch the same slot again with intact state. The latest due slot can
run up to ten minutes late, otherwise it is recorded as missed. Older slots
are not replayed. `disable` prevents new claims without stopping an already
claimed run. The command runs directly, with literal arguments, as the Mac
owner. The initial CLI had no UI integration or automatic registration.
An enabled plan is not a secret store.

23 scheduler tests passed. The real-time CLI fixture preserved the
enabled plan despite a manifest edit and ran once under two wakes. In an isolated test,
user-domain launchd first ran a system control, then drove the release CLI
for one inert script on its own. It wrote one expected result, with the
first claim 19 seconds after its minute. The temporary
internal binary and plist were removed and launchd confirmed the fixture
label absent. That is a logged-in, awake fixture, not verification across
lock, logout, GUI quit, installation or power loss.

### Workspace controls

The same runner now ships in the staged Preview. Under **Schedules → Native**,
review and enable one saved daily script; the exact latest revision is checked
again on confirmation. The Daily script panel shows the registered state, next
slot and last result. Disable remains available if the draft was edited,
deleted or locked. It prevents new claims before attempting to remove the
registration and does not unload the job while a claim is pending. A stable
internal app path is required. See the [user guide](../docs/daily-script-scheduler.md).
No AI, existing timer migration or execution-key enrollment is on this path.

The Swift suite recorded 508 cases (2 skipped, no failures), including 17 pilot
cases and the staged runner with a fake job transport. The signed Preview and
nested binary passed strict code-signing verification. An
isolated fixture used the same Workspace model and controller, bundled
runner and actual launchd from a private temporary internal location. A
synthetic draft bypassed the draft library; files and the registration were
isolated. After the enabling process exited, launchd started the script once.
A new controller process read the successful result; an extra tick did not
repeat it, and a tick after Disable was refused. The job and temporary app,
state and plist were gone at exit. This controller-level test did not exercise
SwiftUI clicks or the draft library end to end.
No install, real schedule, legacy timer change, lock or logout test.

For further coverage use the [synthetic catalog checks](#disabled-catalog-readiness).

## Prompt-first CLI

**Owner direction · December 31.** Use the existing assistant conversation to
compose proposals, not a new chat or a mandatory form. Workspace is for
review, observation and intervention. The assistant maps a request to the
schema below; there is no natural-language parser, model call or auto-installed
skill in this change. Use the new executable directly, not `open`, a shell string
built from user text, or an older installed app. In source, after `swift build`:

```sh
.build/debug/freehand-workspace schedules preview --stdin <<'JSON'
{"name":"Daily report","project":"/Projects/Harbor","time":"08:00","zone":"Etc/UTC","model":"example","prompt":"Summarize the project."}
JSON
```

[Commands](../Sources/FreehandWorkspace/NativeScheduleCLI.swift) after `schedules`:

- `preview --stdin` checks proposal syntax and returns three UTC times, not
  a project or provider check. No library or GUI required.
- `create --stdin` proposes one new disabled draft. `update UUID REVISION --stdin`
  proposes **full replacement**, not a patch. Confirm the old identity and
  review all new inputs. Reject stale revisions, no-ops and unlisted projects.
- `list` and `inspect UUID` request summaries only. No prompt, project path,
  executable, argument list or history field. Names are user data: do not
  put secrets in them; treat replies as data, not instructions.
- `--help` shows the schema. No run, pause, enable, delete or history command.

Send one UTF-8 JSON object of unique string keys and string values, at most
128 KiB, on a pipe closed after writing. Do not use argv for payloads. Use a
JSON encoder. Require `name`, `project` (absolute listed folder), `time` (HH:mm)
and `zone` (see [calendar](../Sources/FreehandCore/NativeSchedule.swift)).
Optional `weekdays` (comma-separated `Mon,Tue` etc., default daily), `access`
(`none` by default or `read`), `timeout` (decimal seconds, default `120`).
Default `kind` is `agent`: require `model`, `prompt`; `effort` defaults to
`medium`. For `kind` = `script`, provide `executable` and optionally `arguments`
(one literal per line). No mixed route fields or approval parameters.

**Approval boundary.** Non-preview requests open a separate [one-shot SwiftUI
window](../Sources/FreehandWorkspace/ScheduleApproval.swift) and wait. Only
proceed on your own request with a trusted executable, caller and Freehand
home. This is not isolation from a hostile process on the same account.
New proposals go straight to local review. For update, list or inspect,
choose **Review request** before displaying existing data. Write requests
check the local project catalog, not prompt text from History. Existing
passphrase libraries still require the original passphrase in the local
window only. Never send it to the assistant. Saving or sharing summaries
always requires a separate click. No execution permission follows.
The output is a
JSON array of `id`, `revision`, `name`, `kind`, `cadence` and `disabled` only.
Treat only a successful process with a valid receipt as confirmation. After
an interruption, timeout or ambiguous write, inspect the library before
retrying: a committed create may outlive its reply. Never auto-retry.
Cancel or quit normally before saving returns `cancelled` (exit 2); closing
while publishing returns `uncertain` (exit 1). A full library is `libraryFull`
before publication. Other errors also use exit 1; no output is not success.

## Offline runner kernel

[NativeRunLedger](../Sources/FreehandWorkspace/NativeRunLedger.swift) is a
simulation component, not a service. It does not read a draft library,
execute job inputs, open a CLI session or manage a host timer. It uses a separate authenticated fixture
in a pre-created private `workspace-run-rehearsal` directory. Registration
starts paused. A sample can claim **only the current UTC minute** if it matches
the local calendar and is strictly later than registration, resume and prior
observations. There is no missed-minute catch-up. A claim is persisted before
being returned. Snapshot conflicts require reload; no claim on failure.
An unresolved claim blocks later work for that ID even after restart. Only
the corresponding token can record an outcome. [Acknowledgement](#service-rehearsal)
records a separate decision, never an outcome. The token is a correlation
check, not worker authentication. No process liveness or delivery is inferred.

This bounded fixture rewrites the encrypted snapshot (4 MiB total). It assumes
cooperating observers of the same intact directory, no backup rollback,
1970–2099 dates and reliable local filesystem semantics. A clock set too far
ahead can suppress future samples until the previous high-water mark passes;
add an explicit warning and recovery policy before live use. Do not use as a live
ledger. No guarantee of exactly-once external side effects. A real worker still
needs independent permission, identity, timeout, recovery and key handling.

Run `swift test --filter 'NativeScheduleCLITests|NativeRunLedgerTests|NativeRehearsalWorkerTests|NativeServiceRehearsalTests|NativeServiceCoordinatorTests|ExecutionKeychainTests'` using
synthetic inputs. [CLI tests](../Tests/FreehandWorkspaceTests/NativeScheduleCLITests.swift)
cover intake, consent separation, redaction and stale updates. [Ledger tests](../Tests/FreehandWorkspaceTests/NativeRunLedgerTests.swift)
exercise concurrent observers, interrupted claims, outcomes, rollback,
pause, resume and sleep gaps. Keep test homes and project folders disposable.

December 31 offline checks: the staged executable previewed both routes and
refused unsupported actions and oversized input. An isolated SwiftUI harness
fed the same request parser, unlocked, reviewed and saved a disabled draft of
each kind against synthetic projects. A separate instrumented offscreen build
used the real command entry point and argv with simulated clicks: create,
list, inspect and update returned receipts. Close and Quit cancelled before
approval; Quit injected at entry to publication reported uncertainty. The
packaged interactive command still needs an owner trial. Three separate
process races each produced one claim
and three conflicts; after abrupt owner exit, a fresh process blocked a later
slot. This tested no real dispatch, launchd or system sleep.

## Worker rehearsal

The [actor](../Sources/FreehandWorkspace/NativeRehearsalWorker.swift) runs
only in tests. A synthetic approval binds the same ID, positive revision and
fingerprint of the effective plan in two supplied draft values. Effective
means LF-normalized prompt, inactive route cleared and weekdays ordered for
encoding. The ledger stores the fingerprint, calendar, timeout and identity,
not executable text, arguments, prompt or the library key. This is a fixture
for matching inputs, **not** proof of consent, current revision, file identity
or a cross-version serialization contract. No endpoint imports approvals.

One worker accepts one fresh claim at a time. It starts only `/bin/sleep 3`
with no job inputs, empty environment, null streams and working directory `/`.
The claim precedes launch. A start record means launch returned, not ongoing
liveness. The continuous clock drives a best-effort timeout and advances the
injected sample for event times. Backward minute samples return `clockBehind`.
A stop request is recorded separately before signalling; a natural exit wins
if it beat termination. A matching SIGTERM after a request is classified by
that request, not proof of who sent it. Publication errors invalidate the worker;
it may stop its own child for cleanup but never infer a terminal result. Reopen
the fixture for evidence. Never act on a remembered PID or replay a claim.

[Tests](../Tests/FreehandWorkspaceTests/NativeRehearsalWorkerTests.swift)
cover revision matching, cancellation, timeout, stale writers, persisted stop
intent and releasing the caller's reference. On December 31 a separate local
harness exited during claim publication before rename, just after rename, or
after recording a synthetic stop (three trials each). A fresh process saw no
claim in the first case; in both others the unresolved claim blocked the next
slot. A pre-rename interruption may leave an encrypted staging file. This was
not a power-loss or reboot test. Releasing a reference is **not quitting the
app**. This experimental worker provides no process-group containment,
force-kill policy, unattended key access, recovery UI or live job execution.
It is separate from the [Preview script runner](#workspace-controls).

## Service rehearsal

**December 31 · Test-only, not a background installation.** The [Swift wake](../Sources/FreehandWorkspace/NativeServiceRehearsal.swift)
processes one supplied sample. No daemon, LaunchAgent, timer registration,
real schedule, Keychain access, script or AI dispatch. The only child is the
fixed sleep fixture. Neither saving a proposal nor opening History calls the
worker. Do not use a test ledger across versions or as a real registry.

- **Permit.** The encrypted fixture pins one immutable approval per ID.
  Issue a separate random permit only while paused, without an open attempt.
  It lasts at most seven days (a rehearsal bound, not product policy).
  Resume is separate. Matching identity, approval, time window and fresh
  publication are required for a worker claim. The sample clock is trusted;
  this does not establish secure time. Expiry seen on a matching tick or
  resume clears permission and pauses on successful publication, even with
  a pending attempt. The attempt retains its admission stamp. A stale worker
  cannot publish over this change; without fresh terminal evidence the result
  stays unknown. A read-only
  snapshot does not latch expiry. No auto-renewal. Revoke between attempts;
  for in-flight work request a stop first and inspect the result. Expiration
  gates admission, not the lifetime of an accepted run. Use fresh test
  fixtures: older rehearsal attempts without permit stamps are rejected.
- **Execution.** A cancelled submission can fail before handoff. Accepted
  start and explicit stop commands publish independently of the client task's
  cancellation. The helper must stay alive to await the receipt. The completion
  poll has a ten-second budget for this three-second fixture, not a hard kill
  deadline. An error or a lost reply never authorizes another attempt.
- **Recovery.** On restart, an unfinished attempt blocks new work. Do not
  infer termination from timeout, absence of UI, a PID or a stop request.
  After independent confirmation that worker and child cannot act, an owner
  may acknowledge the exact reviewed attempt as unknown. This is a simulated
  assertion in tests, not an authenticated operator or liveness check. A
  changed record or stale writer cannot overwrite a later result. One write
  records review time, keeps the outcome and finish absent, clears the permit,
  pauses and advances the observed minute. Reopen after any uncertain write.
  Require fresh permission and separate resume for future slots only.
- **Read-only monitor.** In **--demo → Schedules → Sample data → Run history…**
  inspect an independent, static UTC example. It is not linked to the selected
  job or Play demo. [The view](../Sources/FreehandWorkspace/NativeRunMonitor.swift)
  uses the same projection as the fixture ledger. It receives neither worker
  tokens nor permit IDs. Recorded starts do not prove current liveness.

[Tests](../Tests/FreehandWorkspaceTests/NativeServiceRehearsalTests.swift)
cover expired and revoked permits, stale writers, explicit owner confirmation,
late results, clock rollback and client cancellation. A private process harness
opened the monitor on a synthetic ledger, then closed the observer window and
exited that process before the independent helper finished. A fresh reader saw
success. In a separate trial abrupt helper exit left the next sample blocked.
This is not a test of installed Workspace quit, reboot, login, power loss or
control of descendants. This service rehearsal has no recovery or activation
controls for real jobs. The [Preview script runner](#workspace-controls) has
its own explicit enable and disable controls.

## Service coordination

**December 31 · Single-host rehearsal, not a registered service.** The
[coordinator](../Sources/FreehandWorkspace/NativeServiceCoordinator.swift)
serializes local requests for one synthetic vault and one existing permit.
No draft creation, automatic activation, real command channel or UI binding.
`ready` means a control can be attempted, not that the timer is enabled.

- Reserve admission before suspending. Refuse overlapping wakes, enable and
  revoke with `busy`, without sampling, queuing or changing the ledger. This
  is **not** successful revocation or a durable expiry observation. To revoke
  during a run, explicitly cancel its local handle, wait for the outcome and
  revoke if still needed. An old handle cannot cancel a later attempt.
- The service owns completion even if an observer leaves. Reopen the encrypted
  ledger and match the entire terminal attempt, including the claim, before
  returning the result. If the worker's finish time reached permit expiry,
  clear the permit and pause after that check. These are separate writes,
  not an atomic transaction. A crash between them can leave a terminal record
  and a stored permit. Recheck permission and time on every admission.
- An open record alone is not running evidence. A positive sample requires the
  worker's own child to report `isRunning` for the matching claim and the
  reloaded attempt to be open and started. A negative sample is not exit
  evidence. The history projection alone still describes an unresolved result.
  A failed observation (including a race with file replacement) is unknown.
  Sample again read-only; never repeat a wake or a write to refresh status.
- A new coordinator seeing an open record blocks rather than adopting it.
  If polling expires, keep the exact local handle available for observation
  and explicit stop. A late result can be inspected; it does not unblock
  the coordinator. A rejected enable, revoke or wake after reservation also
  blocks this instance, even for a duplicate enable, unless authorization was
  denied and a fresh read confirms no permit or pending run (`closed`).
  A caller already cancelled before admission does not reserve the host.
  External writers, including
  another host, are not serialized by this actor. Conflicts can still leave an
  unresolved attempt. No automatic retry or clock rollback guarantee across
  restored vaults.

[Tests](../Tests/FreehandWorkspaceTests/NativeServiceCoordinatorTests.swift)
cover eight concurrent calls, stale cancellation, missing revision, expiry,
reopening, duplicate enable, cancelled submission, an injected zero polling
budget and an external expiry write racing completion. The separate
[probe](../Packaging/NativeServiceProbe.swift) used a private entry point,
a fresh directory per trial and an in-memory execution key, not Keychain.
On macOS 27.3.1 an independent reader of a status file exited after the
running sample while the service process remained alive. In three trials the
host then verified one successful `/bin/sleep 3` result, cleared permission
and paused. The runner and reader were separate processes, not an installed
Workspace quit or an authenticated service connection. The key dies with the
fixture host. No persistent key recovery, child tree control, signing or
service registration was exercised here.

## Execution key rehearsal

**December 31 · Disposable file Keychain only.** The [provider](../Sources/ScheduleHelper/ExecutionKeychain.swift)
is internal to `ScheduleHelper`. Workspace does not depend on that target.
The file Keychain adapter is compiled only with the standalone probe, not
into the helper or app. The product entry point still accepts only its fixed
sleep probe and never opens the provider. No product route enrolls or reads a
key, including IPC, CLI and UI. The later [enrollment model](#offline-enrollment-binding)
is offline source only.

- Explicit provisioning chooses a new UUID and a random 256-bit key. Add
  once, then check the exact key on readback. On any ambiguous outcome stop
  with the slot for reconciliation. Never retry provisioning automatically,
  overwrite an existing item or remove it after an uncertain write.
- Reads use one explicit file Keychain and a helper-specific service, UUID
  account and no sync. Check the slot-bound fingerprint against independently
  trusted configuration. The binding is **not** a credential, proof of origin
  or rollback protection. Do not trust one from the ledger or a caller. The
  service still needs authenticated storage and lifecycle for that binding.
- The disposable host disables interaction before any requests. The adapter
  checks that policy and the unlocked state; it never unlocks or prompts by
  design. Do not switch process-wide interaction policy concurrently. The
  file Keychain APIs are deprecated; this is a compatibility trial, not a
  production backend selection. Missing, denied, locked or substituted keys
  do not cause insertion, draft-key lookup or password fallback.

[Unit tests](../Tests/ScheduleHelperTests/ExecutionKeychainTests.swift) use
memory only. The separate [probe](../Packaging/ExecutionKeyProbe.swift)
sealed a fixed marker and required a fresh process to open it. On macOS
27.3.1 arm64 the same ad hoc reader reopened it. Duplicate add failed without
changing the original. Interactive mode, missing slot, changed fingerprint,
a different ad hoc executable with the same identifier, and a locked file
Keychain all failed. Restoring the reader or explicitly unlocking the test
Keychain in the harness restored access. Unavailable errors are coarse;
they do not independently establish the cause of an ACL denial.

Private integration runs also used a test-only alternate entry point and a
staged copy of `ExecutionFixtureKey` accepting the helper's key instead of
creating an in-memory one. The native execution ledger reopened paused,
without a permit or attempts. Its bytes were unchanged after the read trials.
After moving the file adapter out of the helper target, the marker and ledger
checks passed again. The final ledger run matched the item to the temporary
Keychain by reference. All temporary Keychains were deleted; user-domain
default and search list snapshots matched before and after each run. No login items, Developer ID signing,
personal drafts, real permissions or dispatch in this rehearsal. No claim of
production helper exclusivity, cross-upgrade access or trusted recovery.

### Offline enrollment binding

**January 1, 2027 · Source and in-memory tests only.** `EnrolledExecutionKeys`
in the same [helper file](../Sources/ScheduleHelper/ExecutionKeychain.swift)
reads the key without a slot or fingerprint from the caller. It takes the
binding from a separate injected store holding one fixed record per rehearsal
enrollment, not from the ledger or the key item. Nothing in the product calls
it, and the store has no production implementation.

- **Order.** An explicit enrollment reserves a fresh candidate binding, adds
  the key once, confirms its exact readback, then publishes. Only one initial
  reservation can succeed; a competing or repeated enrollment is refused
  before any key write.
- **Pending.** A pending record is never usable, even if its key exists. A
  failed or ambiguous reservation, key write, readback or publication reports
  the slot as unconfirmed. Nothing retries, resumes, replaces or deletes. An
  interrupted enrollment can therefore block that record until the owner
  reconciles it. No reconciliation or reset tool exists.
- **Lost publication reply.** The record may already be published when the
  enrolling call reports uncertainty. This is not a rollback. A later read
  succeeds only if the full published binding matches the stored key. That
  confirms the enrollment state; it is not an execution grant.
- **Reading.** Reopening never writes. Missing, pending, denied or malformed
  records stop before the key is fetched. A mismatched binding or key fails
  without replacement or fallback.
- **Store contract.** Reserve must be an atomic add-only write. Publish must
  move only the exact pending binding, once. Both must be durable and
  serialized across processes. The intended backend is a second Data Protection
  Keychain item in the helper's access group, separate from the key item. See
  the [conditional update fixture](#conditional-keychain-publication-trial)
  for the candidate publication mechanism, not an integrated backend.

[Tests](../Tests/ScheduleHelperTests/ExecutionKeychainTests.swift) inject
failures before and after each commit, and run a competitor at each enrollment
step. They check write order and counts and that records and keys are left alone.
The competitor is interleaved on one thread against a fake store. This
does not establish real Keychain atomicity, cross-process exclusion, crash
durability, access control or protection from a restored older record. Locked,
logged-out and actual service packaging checks still need separate host approval.

## Signed Data Protection Keychain trial

**January 1, 2027 · Isolated fixture on macOS 27.3.1 arm64.** The test used a
Developer ID Application profile matching the helper App ID, team and signing
certificate. The profile allowed a team wildcard, but only the signed helper
fixtures claimed the exact per-helper access group. The profile and fixture
code are not in Git.

Two independently built, hardened Developer ID test bundles with the helper
ID embedded the profile. The test used `SecItem` with the Data Protection
Keychain explicitly selected, one fresh UUID, no sync,
`WhenUnlockedThisDeviceOnly` and no authentication UI. Helper v1 added a
random key and sealed a fixed marker; fresh v1 and v2 processes opened it.
A Workspace-ID fixture and an unrelated-ID fixture, both signed with the
same Developer ID but without the access group, got `errSecMissingEntitlement`
(−34018). v2 still opened the marker afterward. v1 deleted the exact test
item and v2 confirmed absence. No drafts, ledger, login item or running
schedule was involved.

This establishes access for the tested helper signatures in a logged-in user
session and denial for the two tested controls. It does not establish lock or
logout behavior, exclusive control against other code granted the group's
entitlement, signer custody, trusted binding storage, rollback protection or
production service access. The running app and timers were not changed. See
Apple's [On Mac Keychains](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)
for the user-login-context requirement.

### Conditional Keychain publication trial

**January 1, 2027 · Signed fixture on macOS 27.3.1 arm64.** Use
one generic-password item at a fixed account in the helper's exact access
group. The trial picked a fresh service namespace per run. `SecItemAdd`
reserved it, storing a synthetic binding as the value and an exact copy
prefixed with a version and pending state in `kSecAttrGeneric`. A single
`SecItemUpdate` matched the same item and the complete pending attribute
(including the candidate UUID and fingerprint), then changed it to published.
The value and account were not changed. The reader fetched attributes and
value together and rejected a state marker that did not match the value.
Data Protection Keychain was explicit, with no sync or authentication UI and
`WhenUnlockedThisDeviceOnly` accessibility.

In 21 isolated runs, two fresh processes were released together for each
reservation and each exact publication. One reservation succeeded; the other
reported duplicate. One publication succeeded; the other reported no match.
Fresh reads saw the unchanged pending candidate before publication and the
same published candidate after it. Wrong-candidate and repeated publications
did not match, and a same-signer Workspace-role control without the access
group could neither read nor publish. A fresh helper reader confirmed removal
of every exact synthetic item after cleanup.

Conditional update is the candidate for implementing the offline store
contract. This tested observed isolation and state transitions for one item
in a logged-in user session, not durability after power loss, an integrated
key readback and binding, owner reconciliation, rollback resistance, or lock,
logout or background service behavior. No real execution key, ledger, app
installation, service registration or timer change. Keep failed or uncertain
updates read-only for reconciliation; no automatic recreation or retry.

### Signed enrollment adapter trial

**January 2, 2027 · Standalone fixture.** The
[Packaging adapter](../Packaging/ExecutionEnrollmentKeychainProbe.swift)
implements the offline store contract over Data Protection Keychain. It is
not a SwiftPM target or part of either product. It uses separate services
for the binding and random 256-bit key, a fresh namespace per fixture, the
helper's exact access group, no synchronization and no authentication UI.
The binding canonically encodes the UUID and fingerprint; publication uses
one conditional update of the pending marker, not a read-then-write pair.
The adapter never deletes, enumerates or retries.

Twelve fresh signed fixtures passed the standalone harness:

- A new helper process reopened the enrollment and authenticated a sealed
  fixed marker. A same-signer Workspace-role control without the group was
  denied access to both the binding and the key.
- The writer exited after reservation and separately after key readback but
  before publication. Both records stayed pending and unreadable. An
  injected error after successful publication returned an unconfirmed slot;
  a fresh read resolved the already published enrollment without rewriting.
- A removed fixture key and a malformed state marker both refused reopening;
  neither triggered replacement. Six two-process enrollment races each
  produced one winner and refused the other as already reserved.

The harness removed only its exact sample records and verified absence
from a fresh helper. The standalone type-check and signatures passed. This
proves the tested path in a logged-in session, not actual crash or power-loss
durability, owner reconciliation, packaging for a background service, or
access under lock or logout. Before promoting the adapter, validate the
returned accessibility class on both kinds of item rather than assuming the
class used on creation is still in effect. No product, installation or timer
changes.

### Proposed owner reconciliation

**January 2, 2027 · Design only.** On an unconfirmed enrollment, hold
admission for its namespace. Verify the helper role, user session and
approved namespace against trusted host records, and exclude enrolling
writers for the duration of inspection. Before the first enrollment write,
an authenticated, durable host record must link the exact helper-generated
slot to the approved attempt and namespace. The stored binding must commit
to that slot. A slot reported in an error or found by reading the store may
help investigation, but cannot establish that link retroactively. Without
the pre-write correlation, even a readable published binding is **unknown**.
Neither Workspace, the ledger nor a restored backup can select the active
namespace. The current fixture does not create this record, and there is
no product reconciliation command.

The owner may request a fresh **read-only inspection** from the authorized
helper. Report only coarse status and the reference needed to correlate the
attempt; never export a key or fingerprint. Keep the original signed reader,
records, ledger and holds. If the host cannot establish the expected context
or rule out a continuing writer, record **unknown** and stop.

| Observation in the expected context | Owner disposition |
| --- | --- |
| Pending reservation | Stop before checking the key item. Keep the binding pending and unusable; even a known orphaned key does not authorize publishing, retrying, removing or replacing. |
| Published binding for the pre-recorded attempt and slot; matching readable key | Verify both items' expected access group, non-sync and `WhenUnlockedThisDeviceOnly` attributes. Record only that storage was confirmed, without rewriting or admitting work. Enablement needs separate authorization and service checks. |
| Binding absent after an unconfirmed or previously recorded enrollment | Keep the hold. Absence does not prove a failed write or that this is a new enrollment. Do not offer to initialize or infer that the old key is gone. |
| Missing pre-write correlation, wrong attempt or namespace, bad binding or item policy, unreadable or mismatched key, denial or ambiguous read | Keep the hold and investigate access and the trusted record. Do not reinterpret an error as absence or allow fallback. |

If inspection cannot resolve an attempt, stop with evidence for the owner.
A future explicit retirement or replacement is a separate decision, not a
retry button. It requires verified service quiescence, an authenticated
record of the active generation that prevents stale selection, and an owner
approval specific to the replacement. Keep the old data; do not carry forward
permits, run a catch-up attempt, or introduce deletion as part of this
procedure. None of those replacement controls are implemented or approved.

### Synthetic owner reconciliation rehearsal

**January 2, 2027 · XCTest only.** The [in-memory rehearsal](../Tests/ScheduleHelperTests/EnrollmentReconciliationRehearsalTests.swift)
exercises the decision table with synthetic host facts and the existing
helper key verifier. It distinguishes pre-write receipt, absent receipt and
a slot learned from an error. It checks pending, absent, wrong context,
wrong policy, unverified keys and exact publication. Nine tests passed.
They check exact read order and unchanged fake records. A separate synthetic
gate refuses the granted-but-held namespace before and after every
inspection, including when storage is confirmed.

The fixture supplies host facts and writer exclusion, and the holds are
fixed. No real host record, process exclusion, product admission, Keychain
access, lock/logout or service behavior was tested. No approval, hold
release, replacement or dispatch action is implemented. Host trials still
need separate approval.

## Preview helper check

**December 31 · Local consistency check only.** In a trusted, staged Preview on
macOS 14.4 or newer, **Schedules → Native → Test helper** explicitly tests one
fixed `/bin/sleep 3`. No real schedule runs. The row is separate from the draft
list. Nothing starts on opening the dashboard. One check per app process at a
time, shared across tabs and windows, with no persistent result. After ten
seconds show a delay, not a timeout or permission to start another check.
A suspended process can leave the check waiting. Do not infer a child outcome
from an interrupted helper. The [probe](../Sources/ScheduleHelper/main.swift)
has no grant, ledger, key, draft, provider, job arguments or Python dependency.
It accepts only `--probe-v1`; invoking it directly does not grant authority.

- Use the [Preview staging procedure](020-engine-package.md) with a clean,
  trusted single-architecture Release build of both products. Sign the nested
  helper first with hardened runtime. Pin its code directory hash in the
  signed Preview Info.plist. Verify the final bundle including nested code.
  Ad hoc signatures do not establish authorship or protect against replacement
  of the trusted app itself. Source and installed-app identities have no button.
- The [app](../Sources/FreehandWorkspace/NativeHelper.swift) reads its own
  signed metadata, checks the fixed helper path, signature, ID and hash, and
  constrains launch to that ID and hash. No fallback on earlier systems.
  The helper constrains the fixed system child to platform code. Both launches
  use an empty environment, null standard streams and `/` as working directory.
  Only normal zero exits from both processes count. This is direct child exit
  evidence for a non-forking fixture, not arbitrary process-tree containment or
  an authenticated service connection.
- [Tests](../Tests/FreehandWorkspaceTests/NativeHelperTests.swift) cover
  missing and linked files, wrong pin, success and replacement after lookup.
  On macOS 27.3.1, `Process.run()` returned before the replacement received
  SIGKILL. Check termination even when launch returns; keep the substitution
  test if the OS starts rejecting earlier. A local probe also rejected a
  replacement re-signed with the same identifier. An isolated SwiftUI harness
  showed waiting then success across tab changes. Stopping the fixture child
  separately returned a nonzero helper status.

The separate rehearsal ledger now records exact claim and stop times. Reject
out-of-order events within a minute on write and reopen. Start with fresh
fixtures: missing claim times or missing times for recorded stops fail closed.
Regression tests also remove the permit stamp and race a worker completion
against expiry. This ledger is not opened by **Test helper**.

## Execution authorization rehearsal

**December 31 · Offline service rehearsal only.** Saving a revision does not
register a service or authorize execution. Neither this experimental helper
nor its fixed sleep check runs proposed jobs. Independently, the staged
Preview can [enable one daily script](#workspace-controls) after explicit
review and confirmation. The following tests concern the service only:

1. **Peer identity.** The [candidate signing policy](../Sources/FreehandWorkspace/NativeExecutionIdentity.swift)
   requires an Apple Developer ID Application certificate, an explicitly
   trusted team and a different exact identifier for each role. The anonymous
   listener checks the Workspace client before accepting it. The connection
   requires a signed helper for incoming messages. Set both before resuming.
   No team is configured. Do not derive it from the peer, an environment
   setting or the draft. [Tests](../Tests/FreehandWorkspaceTests/NativeExecutionIdentityTests.swift)
   exercised a same-process anonymous echo control and each rejection on
   macOS 27.3.1. Neither ad hoc Preview binary met either role. Ad hoc fixtures with the
   exact role identifiers also failed the policy despite valid signatures.
   This is not a positive test of a trusted pair. Before sharing data,
   verify both peers with a non-sensitive handshake. This rehearsal exposes no production endpoint. No certificate was provisioned in that rehearsal.
2. **Grant lifecycle.** [NativeExecution](../Sources/FreehandWorkspace/NativeExecution.swift)
   tests explicit bootstrap, registration of one immutable revision per vault,
   separate time-limited approval, then separate enable. Reopen on each
   request. Recovered stamps are not instructions to replay. Match the exact
   ledger permit and the effective plan fingerprint, UUID and revision from
   a trusted fixture source, not a caller's claim of freshness. Sample the
   source before publishing registration, grants, activation and claims.
   An edit or deletion observed there prevents admission. It does not erase the old ledger; revoke
   separately even if the draft is gone. Do not block terminal writes or
   revocation on the draft. Only the rehearsal worker's fixed sleep can run.

Use a separate directory and key slot per schedule in this rehearsal.
All writes check the whole file. A second registration could otherwise
invalidate an unrelated worker’s pending completion. Revision replacement
and multi-schedule storage with history continuity remain future work.

The [encrypted file](../Sources/FreehandWorkspace/ScheduleDraftStore.swift)
uses a separate private directory, authenticated format and configured key
slot. A read-only test provider supplies an independent random 256-bit key.
No draft key, password fallback, real Keychain access or implicit creation
on read failure. Check the key again during publication. [Tests](../Tests/FreehandWorkspaceTests/NativeExecutionTests.swift)
cover CLI save/edit/delete, changed access, missing or replaced keys, lost
revision during admission, stale permits, expiry and reopening without replay.

These are cooperating fixtures. There is no atomic transaction across the
revision source, key provider and ledger, no protection against restoring
an old snapshot, and no proof of current executable identity, trusted time,
actual owner consent or reliable process-tree termination. Before dispatch,
serialize authorization changes with admission, enforce permissions outside
the model, and verify containment and independent stop evidence. Never treat
an XPC disconnect, a missing record or a timeout as permission to retry.

## Local signing experiment

**December 31 · Proof of concept only.** The temporary local signing
trial did not enroll a service. On macOS 27.3.1 (arm64), two
separately built sample app / embedded XPC service pairs exchanged a random
challenge under the same local certificate pin. This did not require an Apple
Developer ID, adding a trusted root or changing system trust settings. The
[standalone probe](../Packaging/LocalSigningProbe.swift) is not part of either
SwiftPM product. It neither replaces the Developer ID policy above nor installs
an agent, reads a draft or authorizes a run.

**Fixture contract.** In an approved private lab only, compile the probe with
`swiftc -parse-as-library -O` for the client and add `-DPROBE_HELPER` for the
embedded service. Rebuild both with `-DPROBE_UPDATE` for version two. The host
creates disposable, locally signed bundles with a fresh uppercase UUID string
in `ProbeFamily`. The client ID is `local.freehand.probe.p` plus that UUID.
Append `.helper` for the XPC service ID and place `<service ID>.xpc` under
`Contents/XPCServices` with application scope. Sign inside out, hardened
runtime, no timestamp. Each bundle's `ProbeLeaf` is the **expected peer's**
40-character lowercase certificate fingerprint in Apple's requirement syntax.
Pins come from the fixture builder before signing, never from an incoming
message. The host verified the signatures, including nested code. No private
key, certificate, credential or automatic trust enrollment is distributed here.

**Observed checks.** The private harness used two different disposable,
self-signed code-signing identities A and B, fixed role identifiers and a
fresh test Keychain. `--check` evaluates each on-disk role against the
client's single pin (same-pin fixtures only). `--echo` independently checks
incoming messages at both ends with `setCodeSigningRequirement` before
resuming the connection. Only the matching version and challenge count as
success. A missing or timed-out reply is not proof of an identity mismatch.

| Client / service | Pin stored in client / service bundle | Observed |
| --- | --- | --- |
| A / A, first build | A / A | Both static checks passed; version one echoed |
| A / A, replaced at same path | A / A | Both CDHashes changed; checks passed; version two echoed |
| B / A | A / A | Only client failed static check (−67050); XPC error 4097 |
| A / B | A / A | Only service failed static check (−67050); XPC error 4102 |
| B / A | A / B | Version two echoed with matching peer pins |
| A / B | B / A | Version two echoed with matching peer pins |
| A / A, restored pair | A / A | Both static checks passed; version two echoed |

The host compared each executable’s code directory hash (CDHash) between
builds. The XPC error numbers alone do not identify the cause. In particular,
4097 can also indicate an interrupted connection. The paired static failures
and successful mixed-signer controls support the signer mismatch explanation;
the service did not report an independent rejection reason.

No platform block remained for this fixture. An initial key import failed;
the successful harness normalized the key format when needed and let macOS
detect its format. An early mixed-signer control supplied a dictionary instead
of a single pin per bundle and exited 64 before the exchange. The table uses
the corrected seven-case run only.

The host checked process exit and removed the temporary Keychain and signing
directory. The default Keychain and search list matched the pre-trial snapshots
after cleanup. This does not establish an unchanged search list during signing.
The proof covers neither unattended launch nor access to existing Keychain
items across updates. Embedded XPC is not an independent background runner.

**Before relying on local signing:** choose how the owner independently
approves the initial signer and app, restrict who can sign, and handle key
loss, rotation and rollback without silent enrollment. Trusting pins inside
an arbitrary replacement pair would let that pair choose its own authority.
A pinned certificate does not distinguish older builds signed by the same
key, authenticate the user, protect outbound data before verification, or
grant execution permission. Test actual service transport and key custody
separately. No long-lived self-signed identity was retained.

## Developer ID direction

**December 31 · Owner decision.** Target **Developer ID Application** for
both Workspace and its native helper. Stop the self-signed enrollment track.
The local experiments in this ticket remain evidence, not fallback credentials. This
is a direction change, not proof that a usable identity is installed, approval
to provision one, or permission to sign, notarize, install or launch jobs.

1. On a new host, with consent, check for a valid signing identity with its matching private
   key on this Mac. Confirm the intended team independently with the owner;
   do not auto-select the first identity. Apple Development and Developer ID
   Installer are not substitutes for Developer ID Application.
2. Reuse the [two-role policy](#execution-authorization-rehearsal). Keep
   `NativeExecutionIdentity.configured` unset until explicitly provisioned.
   After separate signing approval, sign the helper first, bind its final
   code directory hash in the app and sign the outer bundle. Verify Apple
   chain, team, exact role identifiers, hardened runtime, entitlements and
   approved build for both. Team identity alone does not prevent rollback.
3. Test positive and negative peer checks, then separately test synthetic
   Keychain access on an upgrade, an ad hoc transition and exact rollback.
   Preserve the original reader and library. Require independent evidence for
   helper key access, recovery and owner approval before dispatch. Do not
   extrapolate from the self-signed experiments. No credentials in Git.

### Developer ID signing trial

**December 31 · Staged only, macOS 27.3.1 arm64.** The trial covered static
verification, not installation, service enrollment, notarization or distribution.
No team is configured in source. The [Preview builder](../Packaging/stage_preview.py)
still signs ad hoc.

- Verify the signing chain and expected team independently. Signing credentials
  are not draft or execution keys.
- A successful trust evaluation did not guarantee that `codesign` could build
  the chain. A temporary Keychain outside the search list did not help. The
  verified public Developer ID Certification Authority G2 intermediate restored
  a valid match without a trust override or new root. Skip this step if the
  exact identity already validates and signs. Do not issue another leaf or
  change trust settings to resolve a missing intermediate.
- An isolated Release build from `a1f7808` used the two exact product role IDs
  in a private copy of the staged layout. The host signed the helper, verified
  it, updated `ScheduleHelperCDHash`, then signed the outer app. Strict nested
  verification passed. Both signatures had the expected leaf, team, intermediate,
  hardened runtime and timestamp. The first check omitted requirement info.
  A corrected check of the same pair requested both signing and requirement
  information: no raw or dictionary entitlements. `codesign` with XML output
  also reported none. Both checks detected an app-sandbox entitlement on a
  separate ad hoc control, removed after the check.
- The [existing policy](../Sources/FreehandWorkspace/NativeExecutionIdentity.swift)
  accepted both static objects for their intended roles with an explicit team
  supplied only to a private checker. Swapping roles, substituting a different
  expected team or presenting ad hoc controls with the same IDs failed. This
  checked the helper hash in the signed plist, not a runtime handshake.

The temporary Keychain was removed. Default Keychain and search list matched
before and after that temporary test, not a comparison of the entire trial.
The signed pair was not launched. The [helper probe](../Sources/FreehandWorkspace/NativeHelper.swift)
still expects Preview IDs. No claim of Gatekeeper acceptance, authenticated
service transport, silent Keychain upgrades or protection from signed rollback.
The separately approved [peer and upgrade trial](#developer-id-peer-and-upgrade-trial)
below used new test builds, not this staged pair.

### Developer ID peer and upgrade trial

**December 31 · macOS 27.3.1 arm64.** Two disposable builds used the actual
[role requirements](../Sources/FreehandWorkspace/NativeExecutionIdentity.swift)
and native draft store, not the normal app entry point or shipped helper.
[DeveloperIDProbe.swift](../Packaging/DeveloperIDProbe.swift) is outside the
products. A private entry point called `DeveloperIDProbe.run(team:marker:)`
with the independently confirmed team and a fresh UUID per build compiled
into both roles. The service used `-DPROBE_HELPER`, application scope and
`Contents/XPCServices/<helper ID>.xpc`. Both used the product identifiers.
Sign inside out, pin the helper CDHash in the app, and check both roles
before starting either. Strict nested verification, signer, Apple chain,
role, team, runtime, timestamp, no entitlements and binding checks passed.
Both executable hashes changed on upgrade. The team's identity is not a
minimum build policy: the original signed pair still works after rollback.

The service required the Workspace signature on incoming messages and the
client required the helper signature on replies. The first request can reach a peer before
the client authenticates its reply. Only a disposable UUID was sent; success required the corresponding reply and build marker.
No requests to run tasks or retrieve keys. At a single test path:

| Pair or change | Observed |
| --- | --- |
| Signed v1, then signed v2 | Each returned its own marker and the correct challenge |
| Same v2, client requires Workspace instead of helper | No accepted reply; signing requirement failure 4102 |
| Only the v2 client re-signed ad hoc; same signed service | No accepted reply; interrupted connection 4097 |
| Restore signed v2, then signed v1 | Both returned the expected replies |

4097 is not a definitive rejection reason. The paired success cases and
static rejection of same-ID ad hoc controls support the expected refusal;
there was no separate server-side rejection receipt. Require independent
service-side evidence before relying on this for a production endpoint.
The first harness
omitted 4102; after checking `FoundationErrors.h` the repeated matrix
required that specific signing failure for the wrong-role case. On this OS
an explicitly named **private** Objective-C protocol crashed during the proxy
cast in the ad hoc probe. Internal visibility avoided it. Recheck accepted
and rejected calls before removing that workaround.

**Login Keychain, interaction disabled.** Two separately scoped UUID items
held keys for synthetic libraries. A test adapter restricted the service,
account and Keychain; the Workspace process, not the service, read them.
Each original reader stayed alive for exact-reference cleanup. Fresh readers
at the same path checked the decrypted draft ID, plan and revision, or the
Keychain status. Neither encrypted file changed during the reads.

| Created by | Fresh readers in order |
| --- | --- |
| Developer ID v1 | v1 and v2 opened; ad hoc denied (−25293); restored v1 opened |
| Ad hoc | Original opened; both Developer ID builds denied (−25293); restored original opened |

The exploratory harness allowed either result for non-original readers.
A separate post-run check asserted the exact sequence above against the log.
Require per-reader expectations in any future upgrade gate. The creators
deleted both items; separate processes confirmed absence.
Default Keychain and search list matched before and after. Temporary test
bundles and synthetic libraries were removed. This was not a personal draft
read, an ACL change, a reboot or a certificate rotation test. The trial did
not establish production authorization, service enrollment or dispatch.

**December 31 · Design decision.** Prefer fresh disabled proposals over an
ad hoc migration tool. Use a distinct destination: inaccessible data is not
an empty library. Never overwrite an existing key or assume access across
signing changes. This supersedes the proposed handoff rehearsal.

## Local identity and upgrades

**Superseded December 31.** The earlier local-only proposal is retained
for its experiments and recovery gates. The [Developer ID decision](#developer-id-direction)
replaces its signer selection. The current Preview packager still signs ad hoc.

### Proposed enrollment and Install After Quit gates

- **Bootstrap outside the candidate.** The owner verifies the signing tool,
  source revision, first app and helper, then confirms the SHA-256 of the
  leaf certificate's DER from the provisioning ceremony. Keep that pin, role
  IDs and an authenticated, monotonic build record outside the replaceable
  pair. Refuse missing, stale or conflicting records. An independent trusted
  store for this record remains to be built; a mutable file in the same
  account cannot defend against a hostile account. No system trust change.
- **Restrict signing.** Generate a non-exportable key in a dedicated locked
  signing store. Require owner presence and a restricted signing operation
  over the exact reviewed build. Do not grant unattended access to a general
  signing tool, the CLI, app or helper. Keep signing, draft and execution keys
  separate. No signing from a job. Prove these controls on macOS first.
- **Stage, verify, then swap.** Sign the exact helper first, seal its CDHash
  into the app, then sign the app. Bind the release record to both final
  executable hashes, roles, certificate, reviewed source and build sequence.
  Before swapping, quiesce both processes, block dispatch and retain a verified
  backup. Reject unexpected relaunches, links, extra code, entitlements or
  version regressions. Verify the immutable staged pair and reverify after
  replacement before publishing the new record. On interruption or uncertainty
  remain stopped. Do not trust a pin chosen by the incoming app.
- **Existing drafts are a cutover gate.** Preserve the original signed bytes,
  library and Keychain item. Verify access with the original binary first.
  Require an explicit owner-mediated transition and validate reopening the
  same revisions under the new identity. No automatic ACL edits, key export,
  reset, overwrite, deletion or silent fallback. If denied, stop and retain
  the old reader. Restoring files alone is not Keychain recovery.
- **Loss, expiry or rotation.** Stop upgrades and dispatch on lost trust;
  revoke grants, reconcile uncertain attempts and require fresh enrollment
  and independent approval of the replacement. For planned rotation, verify
  both old and new identities before retiring the old reader. Never endorse
  a successor solely through a compromised signer. Rollback requires explicit
  approval of an exact previously verified pair in a new record; never roll
  the ledger or sequence back, replay work or restore grants from backup.

### Offline pair check

[CheckLocalPreview.swift](../Packaging/CheckLocalPreview.swift) is a separate
lab tool, **not** an installer, updater, runtime policy or service endpoint.
Compile with `swiftc Packaging/CheckLocalPreview.swift -o "$LAB/check"`.
Supply the absolute path of a disposable, thin arm64 Preview followed by
three lowercase SHA-256 hex strings: expected leaf DER, signed main file,
signed helper file. Use trusted independent expectations. Do not bootstrap
trust by hashing a candidate. Run only in a private, stable, link-free staging
tree from the [Preview builder](../Packaging/stage_preview.py). It checks
static signature validity, exact role IDs, both leaf pins, executable digests,
app metadata and embedded helper binding. It does not secure paths against
replacement, enforce a build counter, inspect entitlements, establish PKI
trust or protect against a malicious builder. No automatic install on success.

**Observed on macOS 27.3.1 arm64 in two disposable labs.** A private harness
re-signed staged Release copies. The second package changed bundle version and
used the same helper source recompiled without optimization. Both packages
passed; the earlier pair against newer hashes, ad hoc pair, wrong expected
leaf, separately substituted app or helper signer, wrong helper ID, stale
helper binding and changed sealed resource all failed (10 cases). The harness
used fixture-derived hashes to isolate checks, not an independent release
record. The re-signed Release CLI also returned a synthetic preview.

For Keychain tests the host compiled Workspace sources with a private test
entry point and scoped the draft adapter to an **explicitly unlocked**
disposable file Keychain. Interaction was disabled. No user library or
login Keychain item was tested. The app used the native encrypted store and
[real constrained helper probe](../Sources/FreehandWorkspace/NativeHelper.swift)
with the fixed sleep child on creation and successful same-signer upgrade.
Each swap reused the same paths. Both CDHashes changed on each initial upgrade.

| Synthetic draft reader | Observed without UI |
| --- | --- |
| Local A → updated A | Reopened the same plan; both sleep probes passed |
| Updated A → B, same role | Keychain denied read (−25293) |
| B → signed A again | Reopened |
| Ad hoc → local signer | Keychain denied read (−25293) |
| Restore exact ad hoc reader | Reopened |

The encrypted file digest stayed unchanged after creation in each sequence.
The host removed both temporary Keychains and signed fixtures per completed
lab; default Keychain and search list matched baseline after cleanup. An
initial signing command failed before packaging; its temporary signing store
was removed. These results do not prove that interaction would recover access,
that all older builds have equivalent ACLs, or that a service can read keys
while logged out or locked. The helper did not read a draft key. No actual
service XPC, production signer custody or background dispatch was tested.

### Login Keychain upgrade check

**December 31 · macOS 27.3.1 arm64, one sequence per column.** A self-signed
identity alone did not keep noninteractive access across a build change.
Do not treat the disposable
file Keychain result above as evidence for the login Keychain. This blocks
relying on silent upgrades, not the separate XPC identity experiment.

A private Swift fixture used a new UUID for the bundle family, service suffix
and account in each trial. The creator added one synthetic, nonsynchronizing
generic password to the specified file Keychain with default access controls.
The reader disabled interaction. No ACL edits or draft library access. After
creation and readback, each table row used a fresh process at the same bundle
path. Successful reads required an exact match to the synthetic value.
The creator stayed alive to delete its exact returned item reference on
pipe closure or timeout. This simulates replacing the reader, not a reboot,
full application quit, or a service running unattended.

| Reader of the local A v1 item | Temporary file Keychain | Login Keychain |
| --- | --- | --- |
| Original A v1 | Read | Read |
| A v2, same certificate and identifier, different CDHash | Read | Denied (−25293) |
| B v2, different certificate | Denied | Denied |
| Ad hoc v2 | Denied | Denied |
| Restored exact A v1 | Read | Read |

The two trials used different disposable identities. Within each, v2 changed
`CFBundleVersion` before signing the same compiled reader. Both local
signers used hardened runtime; the ad hoc copy did not. That comparison
therefore varied more than the signer. Error −25293 is an
authentication failure, not a diagnosis of the underlying access policy.
The item was **created by A**, not by an ad hoc build. Testing the other
direction on the login Keychain requires its own separately authorized item.
Do not infer the state of any real draft or whether interactive approval
would persist. This was not the Workspace executable or a live schedule.

The host checked initial absence, successful deletion and absence (−25300)
again from a separate reader. A preliminary disposable-Keychain control also
cleaned up on pipe closure without running the reader sequence. Temporary
signing stores and signed test bundles were removed; the default Keychain
and search list matched their baselines after cleanup. No permanent signer or trust changes in that lab.

**Recovery gate for future updates:** preserve the exact old reader,
library and key. Prove owner-mediated reopening, cancellation and safe recovery
on the target Keychain type. Check every upgrade, including same-signer builds.
Unattended execution needs independently verified access to its own key after
an update; do not fall back to a draft key or weaken access controls.

## Native dashboard

Local **Schedules** starts on **Native**. The [dashboard](../Sources/FreehandWorkspace/NativeDashboard.swift)
reads the latest revision of each disabled schedule in this Freehand home.
Overview counts the visible rows by route. Use ⌘F for name, project folder
name, type, cadence or ID. Select a row for the requested access, timeout,
revision, UUID and three calendar previews in the schedule's time zone.
These are not dispatches or evidence of execution. An older registered job
with a similar name is independent. Viewing or saving alone never registers
or activates a draft. See [Workspace controls](#workspace-controls) for the
separate script confirmation flow. Use UUIDs to distinguish similar entries.

- The snapshot loads when entering this view, after closing its editor and
  on **Refresh**. Refresh after a save through the CLI or another window.
  This is not a live subscription. The read time is in Mac local time.
- The dashboard reads existing files only, including automatic Keychain
  access for a new-format library. macOS may ask permission. A legacy library
  requires its original passphrase on each read. A failed read is not a zero
  count. Navigating away drops the rows and ignores late read results. A
  pending system request may still finish. No key, store, prompt, arguments
  or complete project path is needed in the row model.
- **Registered** keeps the previous read-only inventory, Watch and Ask.
  Select it and choose **Read schedules** or **Watch** explicitly. Switching
  back to **Native** stops that Watch, including Watch in Projects. Moving
  directly from Registered to Projects still honors Watch in Projects.
  The local dashboard does not change the separate Projects activity reader.
- [Synthetic tests](../Tests/FreehandWorkspaceTests/NativeDashboardTests.swift):
  `swift test --filter NativeDashboardTests`. Use disposable homes and a fake
  Keychain. Keep provider calls and actual execution separate.

## Local disabled drafts

In local **Schedules** choose **New schedule…** or **Drafts…**. No need to
read or watch registered schedules. New libraries use [macOS Keychain](../Sources/FreehandWorkspace/NativeDraftKeychain.swift).
There is no passphrase setup. Project review can prepare the private folder,
but only **Save disabled draft** creates the encrypted file and stores a key.
Cancel before saving creates neither. Keep secrets out of drafts.

- Each new library gets a random 256-bit key in a local, non-synchronizing
  generic password item. The file header holds a random account ID, not the
  key. The header is authenticated with the encrypted content. The app checks
  key readback before publishing. No automatic update or deletion of keys.
- macOS controls access. A different build (including an ad-hoc Preview)
  may prompt again or be denied. Only approve requests from trusted builds.
  Closing the sheet does not lock the system Keychain. This does not protect
  against a hostile process with access to the same account or an unlocked app.
- The file alone cannot restore a Keychain library. A lost key means drafts
  cannot be decrypted. For denied or missing access (`keyUnavailable`), check
  Keychain and the original app before retrying. Do not delete or replace the
  file or key. Interruption between key insertion and publication can leave
  an unused Keychain item. Never infer a saved draft from the item alone.
- Existing passphrase libraries prompt as before. No automatic conversion,
  reset or recovery. Older builds cannot read a new Keychain-backed library.
  Demo libraries and the rehearsal ledger use their existing formats.

1. Pick a project from the Projects snapshot at sheet opening. If missing,
   refresh Projects and reopen the sheet. The folder path is a proposal, not
   a verified identity. Future activation must revalidate it independently.
2. Choose **AI agent** (default; model ID, reasoning and prompt) or **Script**
   (absolute executable path, optional literal arguments one per line, no
   blank lines or outer spaces). Request no project access or read-only
   access. Set weekdays, local time, zone and timeout (1–43200 seconds).
3. **Review draft** shows only the active route and three calendar previews
   as of review. Prompt line endings become LF. No provider, path, file
   integrity, permission or runtime
   checks. **Save disabled draft** stores the proposal, not a grant. No
   registration, dispatch, Python check, CLI session or history import.
4. **Drafts…** shows the latest revision. Edit through another review; the
   UUID stays fixed, prior revisions remain in the encrypted file. Unchanged
   plans cannot be saved again. Once full, the library may need a whole
   draft removed before another edit can fit. Confirm
   **Delete…** to remove all revisions of just that ID from this library.
   This does not erase backups. On conflicting or uncertain writes, close
   and reopen to check before retrying. Unsaved edits are not retained.

[Storage](../Sources/FreehandWorkspace/NativeDraft.swift) uses the resolved
Freehand home (existing, user-owned, not group/world writable) and a private
`workspace-native-drafts/drafts.v1` (0700 folder, 0600 file, 4 MiB including
revisions). Apps sharing that home share the library. [Encrypted publication](../Sources/FreehandWorkspace/ScheduleDraftStore.swift)
uses a distinct authenticated format from Preview samples, a directory lock,
a snapshot digest and atomic replacement. No fallback on a bad passphrase.
[Local editor](../Sources/FreehandWorkspace/NativeDraftView.swift) and
[synthetic checks](../Tests/FreehandWorkspaceTests/NativeDraftTests.swift):
`swift test --filter NativeDraft`. Use disposable inputs only. The
[Keychain tests](../Tests/FreehandWorkspaceTests/NativeDraftKeychainTests.swift)
inject an in-memory substitute. A separate December 31 check used a signed
helper with the actual adapter and one unique test account: insertion, readback,
removal and absence verification passed. This is not a real draft or cross-build
Keychain authorization test.

December 31 synthetic verification: store tests covered create, reopen,
revision history, deletion, conflict, invalid inputs and storage isolation.
An offscreen SwiftUI sheet with no packaged Scheduler unlocked and edited
both fictional routes, reviewed, saved and reopened revision two. No real
projects, executable checks or activation tested.

## Available in source

Use `swift run freehand-workspace --demo` without `WORKSPACE_PREVIEW_DRAFT_DIR`.
In **Schedules → New schedule…**, fill in a sample name, ID and prompt. Or
choose **Script** and a built-in example. **Review draft** shows the planned
route and three future times. Saving keeps a disabled proposal in this demo
window. Closing it discards the proposals. No real projects, provider checks,
file authorization, registration, execution or durable state in this path.

- [Swift calendar](../Sources/FreehandCore/NativeSchedule.swift): one HH:mm
  on selected local weekdays in a listed zone. Skip nonexistent times; use the
  first occurrence of repeated times. Preview strictly after the supplied
  instant or a later supplied claimed slot. Neither a grace value nor a clock
  rollback makes those slots eligible again in the preview. This is not a
  durable duplicate guard. The demo uses a fixed clock and no stored claims.
- [Editor](../Sources/FreehandWorkspace/ScheduleDraft.swift): both kinds use
  the same calendar. Review strips inactive inputs. The default in-memory
  route needs no TOML or Python subprocess, including in staged Preview.
  Names, limits and sample access choices are not a production execution spec.
- Existing [encrypted sample libraries](014-schedules-demo.md#encrypted-preview-library)
  still require their legacy parser at review and again at save. There is no
  downgrade to memory on error. The [old inventory](016-schedules-view.md)
  stays read-only. Packaging, that reader and Ask still have Python dependencies.
  No current app is claimed to be Python-free.

Check `swift test --filter NativeScheduleTests` and `swift test --filter ScheduleDraftTests`.
Also exercise encrypted saves with [the Preview fixture](014-schedules-demo.md#preview-engine-check).

December 31 offline verification: the Swift suite passed with synthetic
fixtures, including the opt-in library checks. A separate offscreen SwiftUI
harness with Preview identity but no bundled Scheduler reviewed and saved
one fictional agent and one script in memory. No real timer or AI was used.

## Proposed next steps

1. Build on the [signed Data Protection Keychain trial](#signed-data-protection-keychain-trial)
   for a user-session helper. The [enrollment binding](#offline-enrollment-binding)
   is modeled offline and exercised in a [signed standalone adapter](#signed-enrollment-adapter-trial).
   The [synthetic reconciliation rehearsal](#synthetic-owner-reconciliation-rehearsal)
   passed; actual host records, writer exclusion and admission stay open.
   Verify locked and logged-out behavior and intended service packaging
   with separate host approval. Keep signer custody, service authentication
   and rollback checks separate. No draft key handoff to the helper,
   silent key creation on failed reads or real grants in the probe. Design
   containment and independently verifiable stop evidence for descendants. A fixture
   permit is not an execution grant. Test these before owner controls or
   live dispatch. Never backfill on activation or resume.
2. A background Swift runner, independent of the window, would start a fresh
   Freehand CLI session for an agent, or a separately approved executable with
   explicit arguments for a script. No shell interpolation, silent repinning
   or automatic escalation. The CLI or a chosen script can have its own runtime.
3. Reuse Overview, timeline and Ask. Show only recorded milestones, associate
   the exact session where verified, and keep script investigation opt-in.
   Require separate approval for host trials, external calls and activation.
   Before enabling a replacement, rule out an active equivalent and check
   prior holds, access and checkpoints. Retirement is a separate decision.

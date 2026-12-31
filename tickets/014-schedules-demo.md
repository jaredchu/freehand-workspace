# FW-014 · Schedules in the sample workspace

**Implemented in source for `--demo` only.** Not part of v0.6.0. This is a
timer simulation, not the installed timer inventory. The existing
[scheduled session badges](013-scheduler-status.md) in local mode are unchanged.

## Try it

[Run the demo](../README.md#try-the-demo). Choose **Schedules** beside **Projects**.
In the sidebar choose **All projects** (ten jobs), Harbor or Orchard (four
jobs each). Search by job or project with ⌘F. The two unassigned jobs appear only in the global list.
Choosing a different scope opens a fresh clock at 09:00:03 ICT on May 12.

- The initial **Overview** shows two running jobs. Select a row for the
  timeline. **Overview** restores the dashboard for that scope and clears
  job search and filters. Enable **Play in Projects** before playback to
  keep the sample clock advancing when switching tabs. The Projects sidebar
  shows sample counts during playback only. No local reader is involved.
- Select **Running** and keep **Mirror assets** selected. **Play demo** moves
  both running fixtures forward. You can also advance one second at a time.
  The script reports four copies, then eight, then fails. Its row stays
  selected outside the filter but stops contributing to the running count.
  Switch to another filter to leave the retained row.
- Reset the clock and inspect **Morning brief**. A sample session, reader
  and reply appear. A saved response is not verified delivery. Expand the
  example question below the timeline; **Run** and **Schedule** change its
  scope. These are fixed examples. Nothing is sent to an AI provider.
- **Needs attention** and **Paused** overlap. **Gallery archive** is paused
  with a registration mismatch. **Rebuild index** failed before session
  creation. **Endpoint check** missed a slot after a successful day. **Scan
  references** has a running record without fresh activity: uncertain, not live.
- Use the **Sample data** menu to simulate an absent or incompatible CLI or
  stale data. Counts and activity are unknown until the sample is restored.

## Disabled drafts

In **Sample data**, choose **New schedule…** to start in the current project
(default Harbor). For a script, enter a name and a new ID such as `demo-copy`,
select **Script** and pick a fictional script. For a document agent, give it a
prompt and at least one sample document to read. Use invented data only.

- **Edit as draft…** uses the selected script or agent, or reopens its saved
  draft. The unassigned agent needs a project. Local timers are not templates.
  Job ID and type stay fixed after creation. ID checks cover both projects,
  unassigned jobs and saved drafts. The sample inputs, prompt and permissions
  are illustrative defaults, not recovered configuration.
- **Review draft** shows effective fields and old values for edits. The three
  times are strictly after the paused demo clock (May 12, 2026), not today.
  The [model](../Sources/FreehandWorkspace/ScheduleDraft.swift) uses a short
  zone list and one wall time on selected weekdays. Skip gaps and use the
  first repeated time, as in [the engine](../Scheduler/freehand_scheduler/local_script.py).
  This is a nominal calendar, not a catch-up or dispatch prediction.
- **Back** retains the form. **Save disabled draft** saves the reviewed values
  only. Find them in **Drafts** across projects, separate from timer counts.
  Closing the demo window discards them unless using the [Preview library](#encrypted-preview-library).
  No automatic assistance, provider checks, project reads or permission grants. The displayed SHA-256 covers the
  built-in example text including its final newline; it is not a local pin.
- [The form](../Sources/FreehandWorkspace/ScheduleDraftView.swift) asks before
  discarding changes with **Cancel**. It shows literal comparisons with line
  endings normalized and outer whitespace removed from prompts. On-failure
  assistance is a preference only. In-memory review now uses [native Swift](022-native-schedules.md).

December 31: the [draft tests](../Tests/FreehandWorkspaceTests/ScheduleDraftTests.swift)
cover zone offsets, DST gaps and folds, validation, inactive fields, ID
collisions, stale edits and preserving the original sample. An offscreen
SwiftUI check entered a script, went back from review and saved it. Another
removed Wednesday from Rebuild index and reopened the draft. Neither used
real jobs or a provider.

## Conversation drafts

In a **generated** history choose **Create schedule…**. A configured locked
library must be opened first. The [picker](../Sources/FreehandWorkspace/ScheduleConversation.swift)
uses the current page only (up to 20 turns). It starts with no messages or
sample documents selected. Each question and answer has its own checkbox.
Messages appear newest first, but the literal prompt follows conversation
order, with a blank line between selections. **Clear** clears the messages.
Cancel the picker and reopen to start over. Nothing reads a local transcript, contacts a
provider or copies the rest of a conversation into a draft.

Check at least one sample document and one message, then **Use in draft**.
The new document agent suggests the sample project, model and effort; no
permissions come from history. Edit old results out of replies before review.
The suggested ID is per project: change it if already used. Switching to a
script removes the prompt and document access from the reviewed proposal.
**Review draft** and **Save disabled draft** use the existing form checks.
Only the opt-in [library](#encrypted-preview-library) uses the [Preview parser](#preview-engine-check).
No timer is created.

December 31: [tests](../Tests/FreehandWorkspaceTests/ScheduleConversationTests.swift)
cover page and project identity, explicit reads, reverse selections, edits,
ID collisions, inactive script fields and the staged parser. An offscreen
macOS SwiftUI check selected Harbor’s reply before its question at turn 9,980.
The saved prompt matched the question then the reply with just `context.md`
selected, in memory and in an opt-in encrypted Preview fixture. With SwiftUI
`List` the synthetic second click was missed twice; the bounded scroll stack
uses independent checkboxes. Recheck both click orders and the saved text
before reconsidering a selectable list.

## Mixed content

**Demo only · December 31.** Choose **Orchard → Check the release build →
Create schedule…**. [Generated records](../Sources/FreehandWorkspace/ScheduleSamplePage.swift)
model one user question, a Vietnamese Markdown reply and a fenced Swift reply
within a single turn. Ten other events are excluded before the demo displays
the page. No raw content or paths from them enter the picker. Each checkbox
uses the page instance, turn and record position, not just role and turn.
Reopening starts with no selections. After **Use in draft**, cancelling now
asks before discarding even an unedited import. A duplicate new ID prompts
for a different ID, not an overwrite.

- Only whole user/assistant text records are eligible. No tool calls,
  results, terminal events, images, attachments (including captions),
  reasoning, context-only, truncated, unknown or metadata records. Extra
  metadata on an accepted message is not part of its text. Reject context
  markers, Unicode format and default-ignorable scalars, and control codes
  other than tab and line breaks. This conservative demo policy also rejects
  legitimate joiners and variation selectors (including some emoji) instead
  of silently changing what would be saved.
- Each candidate uses the draft's line-ending normalization and outer
  whitespace trimming **before** preview. Markdown and code stay literal.
  This does not detect secrets or commands quoted in ordinary prose. Read
  the text before saving; this is not a general-purpose redactor.
- [Tests](../Tests/FreehandWorkspaceTests/ScheduleConversationTests.swift)
  compare all seven nonempty combinations byte for byte through the review
  and request payload. A separate temporary synthetic journal is read by
  [JournalReader](../Sources/FreehandCore/Journal.swift): the caption remains
  visible there, so flattened History text alone is not an import source.
  The demo uses in-memory events, not an adapter for a real journal format.
  Offscreen SwiftUI selected code before the question, skipped the Markdown
  reply and saved only the two selected messages with one sample read in
  both memory and an opt-in encrypted fixture. After importing without edits,
  **Cancel → Keep editing** retained the form with an empty draft book;
  another **Cancel → Discard** closed it with the book still empty.

## Journal changes

**December 31 · synthetic files only.** [Fixture tests](../Tests/FreehandWorkspaceTests/ScheduleJournalDraftTests.swift)
write invented events to a temporary journal. The existing History reader
applies rewinds and supplies turn numbers and byte offsets. The fixture
now [reads the records directly](#bounded-journal-pages), not displayed text.
A caption identical to an eligible reply is still excluded. In this
fixture History counts the context-wrapped user line as a second turn even
though the picker excludes it. Respect that boundary instead of renumbering
replies after filtering.

- The [picker](../Sources/FreehandWorkspace/ScheduleConversation.swift) passes
  a page check to the editor and its immutable review. The test adapter
  invalidates the previous page on navigation and checks the metadata and
  journal snapshots, not a copy of the entire journal. Even an append requires
  reselection. A failed check stays failed. A fresh picker starts empty.
- Check at handoff, review, around engine validation and before committing
  to memory or replacing the encrypted library. A changed source cannot
  substitute new text. A saved draft contains no page check or journal link.
  The tests change the source during both parser calls and just before file
  publication; the existing library stays byte-identical with no staging file.
- An offscreen SwiftUI harness invalidated an injected sample page before
  **Use in draft** and, separately, before **Save disabled draft**. Both
  showed the reopen warning and left the book empty. With no change, **Keep
  editing** preserved the selection and saving retained the request and code.

These checks are not a watcher or a transaction with the source: a change
and reversal between reads or a change after the last check can go unnoticed.
Only the frozen, reviewed proposal is saved. The app demo has immutable
samples, not the test adapter. To include the journal tests that exercise
engine validation and encrypted publication, set `WORKSPACE_TEST_PREVIEW`
to the absolute path of a [trusted staged Preview](020-engine-package.md#offline-checks)
when running `swift test`. Otherwise those tests skip.

## Bounded journal pages

**December 31 · synthetic files only.** The [page reader](../Sources/FreehandCore/ScheduleJournal.swift)
uses a stricter [History index](#session-lifecycle) for drafts. Building it scans the full
journal once. Reading a page checks the snapshot before and after, reads
only indexed candidate offsets and needs no table of expected events. A
same-length rewrite invalidates the old review; a fresh selection can use
the new text. A change just before Review gives the reopen warning.

- Refuse an incomplete index, skipped lines, invalid ranges, more than 64
  indexed entries or more than 512 KiB to read. Skip individual records over
  128 KiB before allocation. Exclusions count indexed entries only, not tool
  events already ignored by History.
- Accept only a narrow flat CLI envelope on disk. Check role and queue status against
  the index. Drop ambiguous keys, unsupported fields, attachments, context,
  truncated text and prelude messages. Unknown metadata excludes the
  record. This is not secret detection or proof of real CLI schema parity.
- [Core tests](../Tests/FreehandCoreTests/ScheduleJournalTests.swift) exercise
  escaped keys, malformed flags, rewinds, limits and mutation during reading.
  The large fixture reuses one index for 20 reads of the final 20 turns of a
  10,000-turn journal. Byte counts measure record payload requested by the
  reader, not filesystem traffic or time spent indexing.

## Session lifecycle

**December 31 · offline only.** The [loader](../Sources/FreehandWorkspace/ScheduleHistoryLoader.swift)
is connected to [synthetic History](#synthetic-history-picker) only. The demo still uses
invented conversations. No setting enables real-session imports.

- [Session checks](../Sources/FreehandCore/ScheduleSession.swift) bind the
  expected session ID and directory to an explicit test home. Reopen
  `session.json` under that boundary without following links below it.
  Check the exact working directory, project, title and interactive flag,
  rather than a formatted title or project basename. Refuse duplicate
  metadata keys and unexpected field types.
- Only draft indexing inspects original top-level keys for ambiguous
  event kinds and duplicate keys on user records before counting turns. Require unique
  rewind keys and a plain nonnegative integer `users` within the current
  turn count. An ordinary History index cannot substitute for this pass.
  This costs an extra structural check per record on first open.
- The loader caches one index, not the transcript. Recheck metadata and
  journal snapshots before reuse. Page reads run in a detached task using
  History's 30-message ranges, newest page first. Navigation revokes the
  prior selection immediately. Explicit close clears the cache and cancels
  pending work. Overlapping same-session requests can reuse the last
  validated index; a failed or cancelled current read drops it. A request
  token rejects even a successful read that arrives after close. Cancellation
  is cooperative, not interruption of an individual filesystem operation.
- [Lifecycle tests](../Tests/FreehandWorkspaceTests/ScheduleHistoryLoaderTests.swift)
  hold a completed read across page and session changes, close and caller
  cancellation. They also test file replacement and reuse of the same index
  over 20 page changes in a 10,000-turn fixture. The separate draft tests
  now use full synthetic session metadata and the same cached reader.

## Synthetic History picker

**December 31 · offline only.** An offscreen test host supplies a sample
library to `LocalHistory` for a disposable Orchard session. No app caller
supplies it, and there is no switch to enable this in personal History.
The ordinary demo remains generated in memory.

- The [picker](../Sources/FreehandWorkspace/ScheduleHistoryPicker.swift)
  requires a completed page. The strict import must match the displayed
  journal snapshot and range. Compare each eligible row by offset, role,
  turn, queue flag and literal UTF-8 text before prompt normalization. The
  display is not a source of prompt text. Suggestions use fictional presets.
- Page navigation, a successful search or outline jump, reload and close
  revoke the old page. File probes run off the UI thread and outside the
  revocation lock. A late positive result cannot undo revocation. This does
  not interrupt a disk syscall or make the last check atomic with saving.
- [Tests](../Tests/FreehandWorkspaceTests/ScheduleHistoryLoaderTests.swift)
  cover a blocked probe, cancellation during import, replacement with equal
  bytes before clicking, and an encrypted draft reopened without its journal.
  The latter needs the trusted staged Preview described [above](#journal-changes).
- Synthetic clicks in the native History view selected code before the
  request, skipped the intervening reply and chose only `context.md`. With
  the Preview engine and a pre-unlocked sample library, the saved disabled
  draft reopened with the request followed by code. Replacing the journal
  with identical bytes before **Use in draft** or **Save disabled draft**
  showed the reopen warning and left each new library empty.
- Wait for Find to finish before opening the picker. Distinguish an empty
  eligible set from a read failure. Locking a library during a save prevents
  a late result from repopulating it. It does not cancel an approved write;
  unlock again to inspect it. The lock regression also needs staged Preview.

The full click harness is private. The focused [picker tests](../Tests/FreehandWorkspaceTests/SchedulePickerUITests.swift)
exercise cancellation independently of that harness.

## CLI-shaped samples and cancellation

**December 31 · synthetic data only.** Compared the installed Freehand 0.2.0
writer (`session.create`, `runtime/agent.py` journal call sites) with
[synthetic records](../Tests/FreehandCoreTests/ScheduleJournalTests.swift).
No CLI conversation was opened or generated for this check.

- The [reader](../Sources/FreehandCore/ScheduleJournal.swift) recognizes the
  timestamp and runtime counter without using either to reconstruct turns.
  A CLI user message needs a literal zero image count or the text-only
  queued + steered pair. Unknown fields, captions, context-bearing first
  messages and partial envelopes are excluded. Marker-free generated samples
  now exist only in the [in-memory demo](#picker-boundaries).
- An assistant record can be partial even with no indication in the record:
  the CLI can journal stopped text like any other reply. The picker warns
  about incomplete replies and sensitive text. Skip exactly 4,000 Unicode
  scalars because of the older export cutoff, even for a complete reply.
- For interactive fixtures, `project` and `cwd` must both match the same
  absolute Harbor or Orchard root under the disposable home byte for byte.
  No title, basename, worktree or null-project fallback. Defaults come from
  the sample, not the session. No messages or document reads start selected.
  A native synthetic click check reopened an encrypted disabled draft with
  only the checked request, Swift snippet and `context.md` read.
- **Cancel** revokes a pending **Use in draft** without waiting for disk.
  On macOS 27.3.1 a retained host could close without SwiftUI disappearance,
  letting a delayed check reach the editor. Also observe the owning window
  and sheet and check presentation again before handoff. Remove the AppKit
  guard only when all four window tests pass without it. The probe can still
  finish; cancellation does not stop a syscall or undo an approved save.

## CLI writer check

**December 31 · offline, test injection only.** The installed Freehand 0.2.0
Python `session.create`, `Controller.turn` and `Agent.submit` wrote disposable
sessions under an isolated home. Network access was denied. Fixed in-process
responses replaced `call_model`; snapshots, watching, auto-title and hook
work were disabled. No CLI terminal, live model or personal profile was used.
This tests the writer and reader together, not provider compatibility.

- Simulating cancellation during a streamed reply produced `assistant` then
  `interrupt`, without a preceding completed `model_call`. Before the change
  the strict reader offered that fragment in all five journals. Afterward it
  offered none. A separate incomplete model call followed by a completed
  continuation exposed only the latter. This is a per-call filter, not proof
  that a whole answer or task is complete.
- The [strict index](../Sources/FreehandCore/ScheduleSession.swift) requires
  a matching runtime turn on a completed, non-compaction call with null
  `incomplete` before a timestamped reply. Only `input_transformations` may
  intervene. Evidence expires on use. An immediately following interrupt
  also disqualifies the previous reply. Keep display offsets and rewind
  numbering unchanged; omit the text from import, not ordinary History.
  Ambiguous call keys or malformed turn numbers block the index. Unsupported
  provider shapes may hide valid replies. The former marker-free fallback is
  removed in [Picker boundaries](#picker-boundaries).
- In the private native harness, Harbor and Orchard opened with no selections
  or reads. Missing project, same basename elsewhere and worktree were
  rejected. The Orchard picker excluded the context-bearing first request
  and stopped fragment. A queued follow-up remained selectable but unchecked.
  After Preview validation, the encrypted disabled draft reopened with only
  the selected request, Swift block and `context.md` permission.
- [Regression tests](../Tests/FreehandCoreTests/ScheduleJournalTests.swift)
  use minimized records, including a snapshot before the interrupt, an
  interrupted reply with apparent completion, hidden context before an
  interrupt, paging and stale call evidence. The [encrypted reopen test](../Tests/FreehandWorkspaceTests/ScheduleHistoryLoaderTests.swift)
  checks the stopped and queued case with a staged Preview (skips without it).
  The generator, session data and screenshots remain outside the repository.

## Picker boundaries

**December 31 · synthetic History only.** Every selectable journal row must
match the [CLI envelope](../Sources/FreehandCore/ScheduleJournal.swift).
There is no per-row format detection. A marker-free assistant consumes any
preceding completion but cannot enter the draft or authorize the next reply.
This checks structure, not authenticity. The generated demo still builds
messages in memory. Ordinary History display hasn't changed.

- **Cancel** during initial loading, closing the host or hiding the app
  invalidates that attempt. Opening the same page again uses a new request.
- Hiding during **Use in draft** retains the selection, not the pending
  handoff. Click again to recheck. **Cancel review** stops the source check;
  **Back** leaves engine validation. Hiding before approval returns a review
  to editing. Neither cancellation nor hiding undoes an approved save.
  Late disk reads can finish but cannot advance the sheet.
- [Window tests](../Tests/FreehandWorkspaceTests/ScheduleHistoryLoaderTests.swift)
  use offscreen clicks, a blocked reader or probe and simulated AppKit hide
  and unhide notifications. The picker-to-editor test requires fresh actions
  before an in-memory save. It does not hide a user's running application.
  [Reader tests](../Tests/FreehandCoreTests/ScheduleJournalTests.swift) cover
  missing markers and extra reply fields with independent call evidence.

Keep the adapter synthetic. A personal History trial would require separate
approval, a selected session and an explicit project mapping. Do not inherit
trust, register a schedule or change a timer.

## Preview engine check

After [FW-022](022-native-schedules.md) this check applies only to the
[encrypted library](#encrypted-preview-library), not default in-memory drafts.
Use a trusted [staged Preview](020-engine-package.md#offline-checks) with
`--demo`, a dedicated library and fictional inputs. **Review draft** starts a local parser check.
**Save disabled draft** stays unavailable until **Engine matched · disabled**.
Expand **Standalone sample TOML** with the disclosure arrow. **Back** discards
that result; a new review needs a new check. A missing engine, timeout,
rejection or mismatch cannot fall back to form-only saving in Preview.

- [Swift](../Sources/FreehandWorkspace/ScheduleDraftCheck.swift) generates
  one in-memory TOML document per review. Document agents share timezone and
  catch-up within a config, so merging into another config is not supported.
  Script drafts use a virtual absolute path, `allow_script = false`, no
  arguments and the hash of fixed sample text. Both kinds use `enabled = false`.
  No user-entered title, prompt or assistance policy is embedded in TOML.
- [Python](../Scheduler/freehand_scheduler/draft.py) parses the sample through
  the same configuration logic used by the CLI, not the CLI's runtime checks.
  It checks access, paths and content in memory. Swift compares the parsed
  identity, kind, timing, timeout, allowed inputs, content digest and next
  three UTC slots with that review. Agent prompt or sample script bytes travel
  separately from TOML on local stdin. Total encoded request limit: 16 KiB;
  shorten the prompt rather than truncate it. No real project or profile
  lookup, file pin, account or model check, registry operation or execution.
- December 31: [staged tests](../Tests/FreehandWorkspaceTests/ScheduleDraftCheckTests.swift)
  covered all five scripts, a Vietnamese prompt, DST gaps and folds, missing
  engine, tampering and mismatched results. [Python checks](../Scheduler/tests/test_draft.py)
  compared a synthetic file fixture and rejected additional access and a
  second job. Offscreen SwiftUI with staged modules saved a script and an
  agent and showed the generated TOML. With the engine absent the Preview
  harness blocked save. This was not an installed-app test.

## Encrypted Preview library

Only in a trusted staged Preview with `--demo`. Use fictional inputs, a
private local test folder outside Git and no active scheduler directory.
Without the variable the demo still saves in memory. For a new library:

```sh
# TEST_ROOT is an existing private, absolute path with no symlink components.
# PREVIEW is the path to the staged .app. Create the folder only once.
mkdir -m 700 "${TEST_ROOT:?}/workspace-preview-drafts"
WORKSPACE_PREVIEW_DRAFT_DIR="$TEST_ROOT/workspace-preview-drafts" \
  "${PREVIEW:?}/Contents/MacOS/freehand-workspace" --demo
```

1. In Schedules choose **Open draft library… → Create new**. Confirm a strong,
   unique passphrase (12 or more characters, up to 1024 UTF-8 bytes). Keep it
   safe. No reset, keychain entry or command-line secret. The first **Save
   disabled draft** creates the library. A missing folder or wrong passphrase
   cannot silently switch to an empty or in-memory library.
2. **Lock** after closing the draft sheet. Rerun the launch command with the
   same folder and choose **Open existing → Unlock**. After editing, choose
   **Previous…** to compare the last version of that draft. Saving the review
   makes it current, retaining the replaced version as the new previous one.
   This is undo, not a backup of a damaged or lost file.
3. If another Preview saves first, preserve any unsaved text privately, cancel,
   lock and reopen. Reconcile changes manually. No automatic merge or retry.

The [store](../Sources/FreehandWorkspace/ScheduleDraftStore.swift) keeps the
sample settings and prompts together in `drafts.v1` (4 MiB maximum). Not
TOML, registry or runnable files. A matching review and a fresh round trip to
[the parser](#preview-engine-check) are required even for restore. A random
16-byte salt and PBKDF2-HMAC-SHA256 (600,000 iterations) derive the AES-GCM
key. Filenames do not include IDs. File size and timestamps are visible.
Use a trusted directory even on volumes that ignore ownership. Encryption
does not prevent deletion, rollback of the whole file, or access to an
unlocked window. Lock releases the book's references, not a memory wipe.

Cooperating writers take a nonblocking directory lock and compare the entire
file revision. A synced encrypted staging file replaces the prior file by
same-directory rename. A crash can leave an ignored encrypted `.pending-*`
file. No guarantee against power loss or a hostile concurrent filesystem writer.
See [storage tests](../Tests/FreehandWorkspaceTests/ScheduleDraftStoreTests.swift)
with `WORKSPACE_TEST_PREVIEW` set to the staged app. Tests cover reopening,
wrong passphrases, tampering, stale reviews, contention, a moved directory,
interruption and per-draft restore. Prompt trimming includes U+001C–U+001F
at the edges, matching the Python parser.

December 31, isolated macOS harnesses with staged modules: offscreen SwiftUI
created a script draft, removed Wednesday, reviewed and saved the previous
version and reopened the daily schedule across four launches. In a separate
process check, two writers started from one revision and only one published.
Killing a third writer after staging but before rename left the published bytes
unchanged and readable. No installed-app, real-job or provider test.

## Timer controls

- Select **Rebuild index** → **Pause timer…**. Check the name, current
  and proposed state and first suppressed slot. **Cancel** changes nothing.
  **Confirm Pause** adds the timer to **Paused** but keeps the failed
  attempt and **Needs attention**. Resume from **Paused**: the row stays
  selected outside the filter. Nothing runs or changes the past.
- **Snapshot report** can resume. Choose **Incomplete change**
  before confirming to model an enabled but unloaded timer. A partial pause
  leaves a disabled but loaded timer. Both need attention, neither counts as
  paused. The view checks the resulting sample flags, reports no success
  on a mismatch and never retries. **Reset demo** restores the original clock
  and all timers. Changing project scope also starts a fresh simulation.
- Choose **Lost reply** and confirm. While waiting, the row shows **Checking…**
  instead of claiming a final state. **Unverified** appears under **Needs
  attention**, not **Paused**. **Check timer state** reads the current flags
  without repeating the action. A fresh complete observation allows a new
  review; it never proves the earlier request succeeded. Reset is disabled
  during a change or check. A project switch resets the timer simulation, not saved drafts.
- **Draft digest** is inside the catch-up window. For these daily ICT samples,
  block both actions from two minutes before the slot through two minutes
  after its ten-minute grace period, inclusive, matching the buffer in
  [the engine](../Scheduler/freehand_scheduler/local_script.py). Real loading
  can start work even outside that window. This is not a dispatch guarantee.
- Drift, busy or uncertain runners and incomplete transitions block review.
  Changing selection, filter or source cancels it. Reviews expire after 60
  real seconds, even with playback paused. Confirmation rechecks the selected
  timer and eligibility. The ordinary demo stays in memory.

## Boundary and checks

[The model](../Sources/FreehandWorkspace/ScheduleDemo.swift) builds synthetic
rows directly, not a decoder for any scheduler format. Labels, stages,
progress, timer state and delivery evidence are fictional observations.
[The view](../Sources/FreehandWorkspace/ScheduleDemoView.swift) advances the
clock in memory. The demo connects to no running scheduler, session or
notification service. Only the opt-in encrypted Preview library uses the local parser.

Run `swift test --filter ScheduleDemoTests` with an isolated `FREEHAND_HOME`.
[Tests](../Tests/FreehandWorkspaceTests/ScheduleDemoTests.swift) cover scopes,
counts, spoken summaries, evidence differences, selection, source loss, expired
or replayed confirmations, window boundaries and partial changes.
See [project context](../docs/context.md#feature-backlog) for native checks.
[Local Schedules](016-schedules-view.md) still has no timer controls.

## Offline engine check

December 31: the [Swift test driver](../Tests/FreehandWorkspaceTests/ScheduleControlTests.swift)
opens a [test-only exchange](../Scheduler/tests/control_fixture.py) for Catalog
export or Snapshot report. It waits for Python to prepare the review before
consuming the same Swift confirmation as the demo. Dropping a prepared
session closes its input; EOF before confirmation causes no dispatch.
Only matching confirmations reach the real `disable` or `enable` functions.
The child uses a temporary private registry, pinned files, fake time and
simulated launchd. Subprocess creation in the fixture is blocked. Neither
app mode runs the driver. No new CLI command, persistent control service or
change to the existing CLI recovery policy.

The [engine](../Scheduler/freehand_scheduler/local_script.py) binds a single-use
confirmation to the effective registration, service target, plist, action and
next slot. It checks again at confirmation and before each mutation, including
both clocks (60 seconds), the buffered window and the expected intermediate
state. A loaded service must have matching identity, path, zero active count,
no PID and explicit idle state before pause. Resume requires a disabled override
and service not found. These observations are about the registered service,
not proof that no detached or manually launched process exists. Absence of
history is not idle evidence.

[Engine tests](../Scheduler/tests/test_controls.py) cover a new busy signal,
changed pins, contradictory or unavailable probes, expiry, window entry,
interrupted resume and a successful return contradicted by fresh readback.
`refused` means this invocation sent no mutation, not that an earlier
invocation did nothing. `partial` means observed mixed flags;
`unverified` means the requested transition could not be confirmed. Never
retry automatically. The interrupted fixture required a separate explicit
disable to restore the disabled, unloaded state. `verified` requires both
steps, engine success and a separate observation of the expected state.

Run `swift test --filter ScheduleControlTests` with an isolated `FREEHAND_HOME`
and Homebrew Python 3.14, plus the [engine tests](../Scheduler/README.md).
The checks are not atomic. Four additional offline regressions cover an
interrupt escaping after enable, failure to unload, loss of service readback
and an error return despite an observed override change. An escaped exception
or missing final reply is unverified, not evidence of cancellation. Do not
retry. An individual command error does not itself decide the outcome: the
engine can continue when independent probes confirm the expected transition.

## Single agent check

December 31, macOS 27.3.1, arm64. One separately authorized disposable
LaunchAgent ran only `/usr/bin/true`, with RunAtLoad and a 60-second interval.
The private harness used a scratch registry, the source engine and the login
GUI domain. It restricted mutations to this label and plist. No app UI,
installed registry, real job, model or production timer was part of this test.

- A linted plist on an external APFS volume with ownership disabled failed
  bootstrap (status 5). The system log reported bad ownership or permissions
  (122). No service or override appeared. This does not isolate the exact
  filesystem check. With separate permission, only the plist was restaged in
  a private temporary directory on ownership-enabled internal APFS under the
  same label. The harness pointed the engine's agents directory there; no
  volume permissions or production path defaults changed. Do not turn that
  exception into a fallback. Recheck the intended installation path separately.
- After loading, the host reported the expected service, path and executable,
  one run, exit 0, idle state, zero active count and no PID. Reviewed pause
  returned `verified` (disabled, unloaded). On resume, the harness deliberately
  raised `InterruptedError` after real enable but before dispatching bootstrap.
  The engine returned `partial` (enabled, unloaded). Explicit disable restored
  disabled and unloaded. A new reviewed resume returned `verified` (enabled,
  loaded). The reloaded service again reported one run, exit 0 and idle state.
- Cleanup booted out the service and removed the plist, its private system
  temporary directory and the test registry. A subsequent probe found no
  service. The unique test label still had an explicit `enabled` override;
  this does not load a service. Other override values matched the preflight
  snapshot. Do not reuse the label or reset the domain to remove the entry.

This checks one engine path, not repeated interval firing, reboot persistence,
process death, atomicity, the installed app or a handoff of existing jobs.
Keep local timer controls read-only. Any further host experiment or real
transition needs separate authorization.

## Confirmation UI check

December 31: an offscreen macOS harness injected the [test adapter](../Tests/FreehandWorkspaceTests/OfflineTimerSession.swift)
into `ScheduleDemoView`. Each review starts a new disposable service in the
sample's starting state. The adapter holds that same fixture for confirmation
and subsequent read-only checks. The Python driver is not part of either app
mode. This does not test a persistent backend, real timers or installed UI.

- Synthetic clicks cancelled a Catalog export review, then confirmed pause.
  Delaying the reply showed **Pausing timer…** before the verified disabled
  and unloaded state. A simulated lost resume reply withheld the outcome.
  **Check timer state** read enabled and loaded without adding to the two
  recorded mutations. The previous outcome stayed unknown. A failed Snapshot
  report load showed **Partial** at both 930×800 and 500×650.
- Tests cover EOF after dispatch, busy service readback, mismatched results,
  switch and reset during a request, late replies and interruptions before
  and after simulated loading. Before load the result was partial. After
  load the flags matched but engine success was missing, so it was unverified.
- On macOS 27.3.1 with Homebrew Python 3.14, reading a 2048-byte bound via
  Foundation stalled after the short ready message while the writer waited
  for confirmation. The test adapter polls and reads available bytes with a
  five-second deadline. Replace that workaround only if the open-pipe
  handshake and disconnect tests pass with a simpler bounded reader.

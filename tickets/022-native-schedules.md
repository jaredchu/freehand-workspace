# FW-022 · Native schedules

**Owner decision · December 31, 2026.** Build scheduling in Swift. Default to
an AI agent; support direct scripts without an AI dependency. Recreate only
selected automations from fresh, disabled proposals. Do not port the Python
Scheduler, import its registry, adopt its timers or replay its history. This
supersedes the Python handoff direction, not the existing operational holds.
Keep originals and evidence intact. No archive or installation is implied.

## Local disabled drafts

In local **Schedules** choose **New schedule…** or **Drafts…**. No need to
read or watch registered schedules. On first use select **Create library**,
enter and repeat a unique passphrase (12+ characters, up to 1024 UTF-8 bytes).
This immediately writes an empty encrypted library. Later choose **Unlock**.
Close the sheet to lock. No password recovery. Keep secrets out of drafts.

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
   and unlock again to check before retrying. Unsaved edits are not retained.

[Storage](../Sources/FreehandWorkspace/NativeDraft.swift) uses the resolved
Freehand home (existing, user-owned, not group/world writable) and a private
`workspace-native-drafts/drafts.v1` (0700 folder, 0600 file, 4 MiB including
revisions). Apps sharing that home share the library. [Encrypted publication](../Sources/FreehandWorkspace/ScheduleDraftStore.swift)
uses a distinct authenticated format from Preview samples, a directory lock,
a snapshot digest and atomic replacement. No fallback on a bad passphrase.
[Local editor](../Sources/FreehandWorkspace/NativeDraftView.swift) and
[synthetic checks](../Tests/FreehandWorkspaceTests/NativeDraftTests.swift):
`swift test --filter NativeDraftTests`. Use disposable inputs only.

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

1. With synthetic data, prove one owner and one durable claim per schedule
   and UTC slot across restarts and concurrent observers. Never backfill on
   activation or resume. Fail closed on an ambiguous prior attempt. Test
   sleep, clock changes, cancellation and recovery before live work.
2. A background Swift runner, independent of the window, would start a fresh
   Freehand CLI session for an agent, or a separately approved executable with
   explicit arguments for a script. No shell interpolation, silent repinning
   or automatic escalation. The CLI or a chosen script can have its own runtime.
3. Reuse Overview, timeline and Ask. Show only recorded milestones, associate
   the exact session where verified, and keep script investigation opt-in.
   Require separate approval for host trials, external calls and activation.
   Before enabling a replacement, rule out an active equivalent and check
   prior holds, access and checkpoints. Retirement is a separate decision.

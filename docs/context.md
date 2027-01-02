# Freehand Workspace context

## Goal

Find an earlier answer and continue in the right project using Freehand's
terminal. Freehand owns models, tools and sessions. Workspace is a SwiftUI
prototype for macOS. Its current priority is native scheduling: review and
monitor work in Workspace without depending on an open window for execution.

## Next session

Verify [Native schedules](../tickets/022-native-schedules.md#schedule-checks)
in a compact window with a new library, saved drafts and an unavailable
library. Check history, Watch and the local Ask preview without sending data.
Browsing or saving a draft never grants execution permission. Keep conversions
from other systems outside the product. A child exit is not proof of delivery.

## Current state

| Surface | What is established |
| --- | --- |
| [Public v0.6.0](release-0.6.0.md) | December 29 source prerelease with question badges and Finder drops. No prebuilt app or native schedules in this release. |
| [Preview package](../tickets/020-engine-package.md#local-workspace) | Preview bundles the Swift runner, Ask bridge and demo validator. [Packaging checks](verification.md#packaging-checks) do not establish live operation. |
| [Native schedules](../tickets/022-native-schedules.md#native-dashboard) | Swift drafts, calendar, dashboard and runner in source. A bare SwiftPM build does not install the app or enable schedules. |
| [Script monitoring](daily-script-scheduler.md#monitor-scripts) | One Schedules dashboard. Watch samples script status; Ask uses a pinned sample. Projects keeps separate session safety checks. |
| [Demo](../README.md#try-the-demo) | Generated sessions, simulated controls and sample history. Not a live connection. |

### Scheduling decisions

- Use Swift, with AI agents by default and independent scripts without an
  AI dependency. Do not adopt legacy timers, import the registry or replay
  history. The [legacy engine](../Scheduler/README.md) and [packaging trials](../tickets/020-engine-package.md)
  are references. The [staged Preview](daily-script-scheduler.md) can enable
  daily or weekly scripts individually, only after a separate review and confirmation.
- Prefer the [prompt-first CLI](../tickets/022-native-schedules.md#prompt-first-cli)
  for proposals and Workspace for review and monitoring. A saved proposal is
  disabled; requested access is not granted access. Keep the manual editor.
  Scripts can request a [late window and job context](daily-script-scheduler.md#script-options).
  Check library compatibility before using these options.
  [Conversation drafts](../tickets/014-schedules-demo.md#picker-boundaries)
  use samples. Personal History requires explicit approval and project mapping.
- New [draft libraries](../tickets/022-native-schedules.md#local-disabled-drafts)
  use Keychain; existing passphrase libraries still need their passphrase.
  Use Developer ID Application for both roles, not self-signing. In a
  [synthetic upgrade trial](../tickets/022-native-schedules.md#developer-id-peer-and-upgrade-trial),
  both Developer ID builds were denied noninteractive access to the ad hoc
  item. Interactive recovery was not tested. Never overwrite inaccessible data.
- The [launchd fixture](../tickets/022-native-schedules.md#single-owner-script-pilot)
  did not verify GUI operation or live delivery. The single-account runner
  does not require the experimental service's execution-key provisioning,
  XPC peer checks, anti-rollback or signer custody.
- The [signed enrollment adapter](../tickets/022-native-schedules.md#signed-enrollment-adapter-trial)
  is a fixture, not a product route. Separate [service work](../tickets/022-native-schedules.md#proposed-next-steps)
  remains open: trusted host records, writer exclusion, authentication,
  packaging, lock/logout behavior and verifiable descendant shutdown.
  Host trials need separate approval. Never substitute draft keys or fixture
  permits for execution grants.

## Feature backlog

The [ticket index](../tickets/README.md) tracks implementation and verification.
See [native checks](verification.md#native-checks) for the Focus Mode counts and
Schedules demo evidence. Keep completed milestones out of the next-session list.

- **Activity:** Decide whether a compact shell or History takes precedence if
  Freehand exits during selection. Observe shell-only output marks, which can
  follow selection rather than the visible pane. [FW-009](../tickets/009-activity-switcher.md)
- **Manual checks:** The full v0.3.0 checklist was not run. Investigate
  rapid relaunch, shell shutdown and discovery issues as reported. Check
  physical Finder drag, F2/F3, keypad Enter, native menu tracking, keyboard
  traversal and VoiceOver labels; synthetic inputs do not establish these.
- **Command lookup:** Check new and resumed Finder-launched sessions. Revisit
  the [PATH workaround](session-internals.md#command-lookup) after launcher changes.
- **Closed:** The owner kept Freehand's newer-lines hint, Page Down and End
  instead of a Workspace overlay. [FW-012](../tickets/012-jump-to-latest.md)

## Next decision

Prebuilt distribution remains undecided. [Signing, notarization and a clean-Mac
check](first-release.md#before-publishing) are separate from local installation.
The owner dropped the `/resume` and web comparison on December 16 to focus on
new sessions. No timings were collected; [upstream replay](https://github.com/microsoft/FreeHand/pull/484)
is background, not a gate.

## Freehand 0.1.5 format assumptions

[Format and rewind rules](session-internals.md#freehand-015-format-assumptions)
are version-specific. Match the exact folder ID and absolute working directory.
Never expose context-only records as prompts. Question badges target the
Freehand 0.2.0 terminal display, not a stable request API.

## Safety

See the [code map](session-internals.md#code-map) and [detailed invariants](session-internals.md#safety)
before changing storage, process handling or session identity.

- Browsing is local and read-only. Rename and Trash target a selected saved
  record, never an inferred match. Recheck identity and snapshots. Trash
  requires all embedded Freehand tabs to exit and must not overwrite or purge.
- Serialize launches, recheck before starting, and retain Stop and Quit guards.
  Switching panes must not restart a process. A project shell can outlive its
  owner; never adopt it into another run. Reopening is manual.
- [Ask Freehand](../tickets/021-ask-freehand.md) sends reviewed text only on
  explicit Send via the active ChatGPT login. Keep secrets out of questions.
  Do not conflate local inspection with consent to share data.

### Projects and new sessions

Only Hide and Add edit Freehand's project lists. Keep pins in app preferences.
Respect canonical folders, aliases and hidden entries. [Project rules](session-internals.md#projects-and-new-sessions)

### New-session sync

Match against a pre-launch baseline. Ambiguity is not ownership. Background
exit or late discovery must not steal selection. [Sync rules](session-internals.md#new-session-sync)

### Activity indicators

Running, unread, question hints and scheduled outcomes have different sources.
Unread does not mean successful. [Activity logic](session-internals.md#activity-indicators)

### Links

Require deliberate opening and validate targets. Reveal files in Finder;
never execute link text. [Link and selection rules](session-internals.md#links)

## Costs

Listing reads metadata, not journal contents. Selecting a session scans its
journal; paging and pins retain bounded data. The largest real journals have
not been benchmarked. [Index and search costs](session-internals.md#costs)

## Limitations

The lock probe cannot detect idle external clients or exclude every concurrent
writer. Refresh for external changes. Terminal-only output disappears on exit;
a forced stop does not guarantee every descendant exits. See [full limitations](session-internals.md#limitations)
for file races, Terminal.app, display sampling and filesystem behavior.

## Tests

Follow [build instructions](../README.md#run) and run `swift test` with
[Preview prerequisites](../README.md#support-and-development) where applicable.
Use an isolated `FREEHAND_HOME`, disposable projects and synthetic sessions.
See [verification notes](verification.md) and the relevant ticket for native
checks. Record results there, updating this page only when the handoff changes.

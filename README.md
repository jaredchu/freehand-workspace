# Freehand Workspace

Find an earlier answer in your [Freehand CLI](https://github.com/microsoft/FreeHand)
history and resume the right session on macOS. Freehand Workspace groups
conversations by project folder, lets you page through long chats, and runs
several Freehand terminals at once.

![Harbor’s gallery conversation open in History, with an unread Orchard session and a running Atlas session in the sidebar](docs/images/freehand-workspace-macos.png)

*Native macOS window from v0.3.0, with fictional projects, conversations and activity.
The blue arrow marks the selected session. Conversation text is shown at 16 pt.*

**Status:** Independent SwiftUI prototype. [v0.6.0](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.6.0)
is a source-only prerelease. Build it on your Mac using the instructions below.
See [which sessions need an answer](docs/guide.md#sidebar-status) and
[drop files from Finder into a live chat](docs/guide.md#drop-files-into-chat).

[v0.6.0 release notes](docs/release-0.6.0.md) · [Release history](docs/first-release.md#v050-source-prerelease) ·
[User guide](docs/guide.md) · [Report an issue](https://github.com/jaredchu/freehand-workspace/issues)

## Run

macOS 14 is the deployment target. To build, use Swift 6.2 or newer and the
macOS SDK. Tested on Apple silicon with macOS 27.2.1 and Swift 6.4.4, not on
a macOS 14 build host. The first
build fetches [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) and its
dependencies. The demo needs no Freehand installation, account or API key.

```sh
git clone https://github.com/jaredchu/freehand-workspace.git
cd freehand-workspace
swift run freehand-workspace --demo
```

## Try the demo

1. Press **⌘F** and search for `Trace`. Harbor and Orchard both have a
   conversation called **Trace the preview delay**.
2. Select Harbor’s 10,000-turn conversation. The latest 20 turns appear first.
3. Click **Older** (⌘[). At turn 9,980, look for “Reuse thumbnails between previews.”
4. Click **Latest** (⌘L) or **Newer** (⌘]), then select Orchard. Its own 13 turns
   should appear.

In current source (not v0.6.0), select the **Schedules** tab beside **Projects**
in the left sidebar. Try **Play demo** on Overview, then reset. Choose
all projects or a sample project, then select
**Running** and **Play demo**.
Watch the script fail while the selected row stays visible. Reset the demo
and select **Morning brief** to follow a fictional AI session. For timer
controls, select **All** → **Rebuild index** → **Pause timer…** → **Confirm Pause**.
The timer changes but the failed run remains. Try **Resume timer…** →
**Lost reply** → **Confirm Resume**. Use **Check timer state** to read the
current sample without retrying. See [timer controls](tickets/014-schedules-demo.md#timer-controls)
for incomplete changes.
Only the demo has these controls. Reset restores all sample timers.
Choose **Run history…** for a separate [read-only service sample](tickets/022-native-schedules.md#service-rehearsal).
This static history is independent of playback, selection and your real drafts.
It never starts a job.

To try [disabled drafts](tickets/014-schedules-demo.md#disabled-drafts), choose
**New schedule…**, or select **Rebuild index** → **Edit as draft…** and
turn off Wednesday. Choose **Review draft** to compare the changes and see
three upcoming sample times. **Save disabled draft** adds it to **Drafts**
for this demo window by default. It never changes or activates a timer.
[Native Swift preview](tickets/022-native-schedules.md) uses the demo clock,
not a Python scheduler. AI agent is the default; scripts are independent.
Only the opt-in [encrypted Preview library](tickets/014-schedules-demo.md#encrypted-preview-library)
still needs the legacy [TOML check](tickets/014-schedules-demo.md#preview-engine-check)
for these drafts. Use fictional inputs only.

To [start from a sample conversation](tickets/014-schedules-demo.md#conversation-drafts),
open Harbor’s 10,000-turn history, choose **Older** → **Create schedule…**,
check the question and reply at turn 9,980 and choose a sample document.
Check the prompt, then **Use in draft**. Edit the proposed settings before
reviewing and saving. This action is not available on local sessions.

Try **Orchard → Check the release build** for a [mixed sample](tickets/014-schedules-demo.md#mixed-content).
Select the question and the Swift block but not the Markdown reply. The
preview should show just those two messages. Code stays text, not a script.

The demo uses generated sessions. It never reads your history or starts Freehand.
Quit with **⌘Q** before switching to local mode.

## Run a daily script

In a staged **Freehand Workspace Preview** on the internal disk, go to
**Schedules → Native**, choose a daily Script draft, and select **Review and
enable…**. Manage one enabled script per Mac account and check its next slot
and last result in Workspace; the app can be closed between runs. See the
[setup and limits](docs/daily-script-scheduler.md). Existing timers are not
imported, and a bare source build cannot enable a schedule.

## Browse and resume local sessions

In current source (not v0.6.0), **Projects** and **Schedules** are tabs at
the top of the local sidebar. **Schedules → Native** opens the
[native dashboard](tickets/022-native-schedules.md#native-dashboard) for saved
drafts. Select a row to see its calendar and check the Daily script panel
for the enabled revision.
Requested access is not granted access. Refresh after a save
from another process. **Registered** is a separate read-only view of existing
registrations. Switching to Native stops registered Watch. Use ⌘F to search. Ask your assistant to [propose a disabled schedule](tickets/022-native-schedules.md#prompt-first-cli)
through the native CLI, then review it in the separate local window. No chat
integration is installed automatically. For manual fallback choose **New schedule…**
or **Drafts…** without reading registered schedules. The [native draft library](tickets/022-native-schedules.md#local-disabled-drafts)
uses macOS Keychain on first save, not a separate passphrase or Python.
Existing passphrase libraries still need their original passphrase. Saving or
browsing never starts a job. In a staged Preview on macOS 14.4+, **Test helper**
checks the [bundled Swift helper](tickets/022-native-schedules.md#preview-helper-check)
with a three-second sleep only. It does not test or execute the selected draft.

For **Schedules → Registered**, [check the prerequisites](tickets/016-schedules-view.md#operational-boundary)
for the trusted runtime (uv Scheduler 0.5.2 in `swift run`, Homebrew Python
3.14 in [packaged local apps](tickets/020-engine-package.md#local-workspace)). Choose **Read schedules** once while idle, or
[Watch](tickets/017-watch-schedules.md) to follow a run timeline. Returning to
Projects stops Watch unless you enable [Watch in Projects](tickets/017-watch-schedules.md#overview-and-background-watch).
An open record does not prove a process is still running.
The [headless engine source](Scheduler/README.md) adds [run events](tickets/018-engine-events.md)
and [runner status](tickets/019-runner-health.md) for new scheduled attempts;
building Workspace does not transfer or change existing timers.
An optional [local Preview package](tickets/020-engine-package.md) includes
the engine source for isolated handoff tests and needs Homebrew Python 3.14.

[Ask Freehand](tickets/021-ask-freehand.md) pins the selected sample. Review
one scheduled attempt or up to four outcomes. Only **Send to OpenAI** uses
the active Freehand profile’s ChatGPT login and quota (uv Freehand 0.2.0,
including in Preview). Check sharing permissions and keep secrets out of your
question. No tools or job changes. Closing Ask discards the conversation.

```sh
swift run freehand-workspace
```

Workspace reads `~/.freehand/sessions` or `$FREEHAND_HOME/sessions` if you set
`FREEHAND_HOME` to an absolute path. **⌘F** matches project names, titles,
session IDs and folders, not message text. Select a conversation to preview it.

- In History, press **⌥⌘F** to [find text in the conversation](docs/guide.md#find-in-conversation).
  Press Return to search across pages and again to move to the next match.
  Press **⌘G** for the [prompt outline](docs/guide.md#prompt-outline) to browse
  prompts or jump to a turn number. Both are in the current source, not v0.1.0.
- Right-click an idle saved session and choose [**Delete…**](docs/guide.md#delete-a-session)
  to move it to Freehand Trash after confirmation (current source, not v0.4.0).
- In a live terminal, press **Ctrl + `~`** (Shift optional) to [open a shell beside Freehand](docs/guide.md#project-terminal)
  in that conversation's working folder. Press again to hide it without stopping a command.
  The shortcut is new since v0.2.0.
- In the current source (not v0.2.0), press **⌘+** or **⌘−** to resize text
  in both terminals and History, including pinned pages. **⌘0** resets to
  14 pt. [Terminal settings](docs/guide.md#embedded-terminal)
- Click the pin in History, then choose a running conversation to [keep that page beside
  the terminal](docs/guide.md#pin-history-beside-a-terminal). This is in the current source, not v0.1.0.
- Right-click a saved session and choose **Rename…**. Return saves the title
  in Freehand's `session.json`; Escape cancels. Available in the current source,
  not the v0.1.0 preview.
- **Resume Here** starts the Freehand CLI in an embedded terminal. Use the arrow
  menu for Terminal.app. Check the displayed folder and session ID first: an
  idle session in another window may not be detected. When a foreground Freehand
  session exits, Workspace normally returns to its saved History if available.
  **Resume Here** is one click away. A [project shell](docs/guide.md#project-terminal)
  you’re using can stay in front instead.
- The current source (not v0.2.0) replaces the terminal tabs with an
  [**Activity** menu](docs/guide.md#activity) at the top of the window. It lists
  questions, unread, running and idle conversations and project shells. If you use Freehand
  Scheduler, it also lists running jobs with saved sessions and results awaiting
  review across projects. Switch a running conversation between **History** and **Live**
  in its header.
- In the current source, **⌘-click** [web links and file locations](docs/guide.md#links-and-file-locations)
  to open a browser or reveal an item in Finder. Plain clicks never open links.
- [Drag files or folders from Finder](docs/guide.md#drop-files-into-chat) onto a live
  Freehand chat to insert their paths. Freehand 0.2.0 can attach images instead.
  Review the draft before pressing Return.
- Press **⌘V** at the embedded Freehand prompt to [paste text or a screenshot](docs/guide.md#paste-an-image)
  in the current source. **⌃V** explicitly pastes an image in Freehand 0.1.5,
  including with older Workspace builds.
- After quitting with resumed conversations running, choose a session from **Reopen previous**
  at the bottom of the sidebar. Nothing starts automatically. See [what is saved](docs/guide.md#reopen-previous-sessions)
  in the current source (not v0.1.0).
- **New Session** starts Freehand in the project folder. The new row appears
  first and follows the session title when Workspace finds a single match.
  See [how Workspace matches sessions](docs/guide.md#new-session).
- With Freehand 0.2.0, **WAITING** means the turn is paused for
  your answer. **QUESTION** means Freehand can keep working. Select the session
  and press **F2** in Live to respond. [Sidebar status](docs/guide.md#sidebar-status)
- **RUNNING** means a turn is in progress. **UNREAD** means a turn ended while
  you were away, not that it succeeded. The current source also shows an unread
  count in the Dock. Press **⇧⌘U** to jump to the oldest unread conversation.
  See [status](docs/guide.md#sidebar-status) and [alerts](docs/guide.md#unread-alerts).
- Press **⇧⌘F** or click the filter button at the bottom right of the sidebar for
  [Focus Mode](docs/guide.md#focus-mode): LIVE, RUNNING, WAITING, QUESTION and UNREAD conversations,
  plus active or unreviewed scheduled sessions in current source. Search narrows that list.

Browsing doesn't change session files. Starting or resuming a session requires
[Freehand](https://github.com/microsoft/FreeHand); the session format integration targets
0.1.5, and the question badges recognize the 0.2.0 terminal prompts.
**Hide Project** and **Add Project Folder** change Freehand’s shared project list. [Project settings and undo](docs/guide.md#freehands-project-settings)

## Support and development

Maintained by [@jaredchu](https://github.com/jaredchu), independently of Microsoft.
[Open an issue](https://github.com/jaredchu/freehand-workspace/issues) with your
macOS, Swift and Freehand versions, steps to reproduce and expected behavior.
Use mock data rather than posting session files, private prompts or credentials.

Run `swift test` for the automated suite. To include the Preview-only parser
and encrypted-library checks, set `WORKSPACE_TEST_PREVIEW` to the absolute
path of a [trusted staged Preview app](tickets/020-engine-package.md#offline-checks).
See the [user guide](docs/guide.md)
for controls and the [project context](docs/context.md) for design decisions,
verification and [limitations](docs/context.md#limitations).

## License and credits

Freehand Workspace is licensed under the [MIT License](LICENSE).
Third-party licenses apply to their respective components: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm/blob/2ac12e98beadedc67cd56e622285a38f369075b8/LICENSE)
and Emil Löfquist’s [Adwaita Dark color scheme](docs/kitty-adwaita-LICENSE.txt).
See the [source distribution inventory](docs/first-release.md#source-distribution-inventory)
for asset provenance and the build dependencies fetched by SwiftPM.

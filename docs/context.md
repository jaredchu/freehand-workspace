# Freehand Workspace context

## Goal

Find an earlier answer in a long conversation and continue in the correct
project using Freehand's own terminal. Keep model, tool and session management
in Freehand. Several embedded terminals, one per session, can now run side by side
in tabs; new sessions can be started in pinned or discovered project folders; a fuller
desktop workspace is still only a possible direction.

## Current state

The app has two modes. SwiftUI is still a prototype choice, not a commitment.

- `--demo` keeps the original mock-up in
  [Workspace.swift](../Sources/FreehandWorkspace/Workspace.swift). It shows four
  generated sessions and never reads or launches Freehand.
- Local mode (default) is in
  [LocalWorkspace.swift](../Sources/FreehandWorkspace/LocalWorkspace.swift). It uses
  `FreehandCore`, a library with no UI that is covered by tests with synthetic fixtures:
  - [Sessions.swift](../Sources/FreehandCore/Sessions.swift): finding sessions, grouping
    them by project and choosing titles
  - [Journal.swift](../Sources/FreehandCore/Journal.swift): journal indexing, rewinds
    and paging
  - [Resume.swift](../Sources/FreehandCore/Resume.swift): resume checks, the lock probe,
    the Terminal launch and the embedded command and environment
  - [Files.swift](../Sources/FreehandCore/Files.swift): file access that does not follow
    symlinks, plus the line reader
  - [Projects.swift](../Sources/FreehandCore/Projects.swift): canonical folders and folder
    identity, pinned-folder storage, the sidebar project catalog, and new-session checks
    and command
  - [WebProjects.swift](../Sources/FreehandCore/WebProjects.swift): reading `config.json`
    `web_projects`
  - [ProjectSettings.swift](../Sources/FreehandCore/ProjectSettings.swift): Hide Project and
    Add Project Folder, the only changes to `config.json`
- [EmbeddedTerminal.swift](../Sources/FreehandWorkspace/EmbeddedTerminal.swift) holds
  `ResumeController`, the app-wide resume flow (both destinations), the embedded terminal
  tabs, the SwiftTerm view and the quit guard. The flow is serialized: idle → checking →
  confirming → launching (re-check) → either a new tab, or opening Terminal → idle. The UI's
  explicit actions (`launch`, `launchNew`) pass through `confirming` in the same main-actor
  step as the preflight result, so no confirmation dialog is shown, but the preflight and the
  final re-check both still run; `request`/`confirm` remain as the two-step form. Tabs are
  separate: each is keyed by the full session ID, owns its SwiftTerm view and PTY, and goes
  running → (stopping) → ended → closed. The controller is owned by the app, not by a view,
  so navigation, preview views and tab switches cannot drop, restart or duplicate a child.
  New sessions use the same serialized flow (checkingNew → confirmingNew → launchingNew →
  new tab) and the same tab lifecycle, under a local tab ID `new-N` that never changes.
  Each tab also carries a "new output while not shown" flag for the sidebar.

## Freehand 0.1.5 format assumptions

- `FREEHAND_HOME` (default `~/.freehand`) contains `sessions/<id>/`. Valid IDs are
  `YYYYMMDD-HHMMSS-` followed by 6 lowercase hex digits. Other names are ignored.
- `session.json` must have an `id` that exactly matches the folder name and an absolute
  `cwd`. `project` and `title` are optional. If there is no title, the app shows the date
  and time from the ID with the hex suffix. A session's last activity is the modification
  time of `log/journal.jsonl`.
- Journal lines are `{kind, text}` objects for `user` and `assistant`. `context_only` lines
  of either role are hidden and never count as a turn. A leading `<context>` block is removed through its first
  `</context>`. If that block is never closed, the prompt is hidden.
  Other kinds are ignored.
- `{kind: "rewind", users: N}` removes everything from the Nth (zero-based) non-queued
  user line onward. Queued user lines never start a turn. Freehand 0.1.5 maps
  `context_only` lines to shared context, so they do not count toward N.
  Displayed turn numbers count only visible prompts.

## Safety

- Reads only, except `config.json` `web_projects` when you confirm Hide Project or choose a
  folder with Add Project Folder (see below). The app makes no network calls and keeps no
  caches or logs.
  Session folders, `session.json`, `log/` and `journal.jsonl` are opened with
  `O_NOFOLLOW`, so symlinks there are refused. Malformed, mismatched or relative-cwd
  sessions are skipped and counted in the sidebar footer.
- Malformed journal lines and a final line cut off by a write in progress are skipped and
  counted. A preview is refused instead of shown when its turns could be wrong:
  - any complete line larger than 16 MB, because it is never parsed and could be a prompt
    or a rewind;
  - a rewind that follows a skipped line which could have been a prompt (unparseable, no
    `kind`, or a `user` line without string `text`), unless the rewind cuts before that
    line. Skipped assistant lines and malformed rewinds do not cause this.
  Without a later rewind, a skipped possible prompt can still shift displayed turn numbers;
  the status bar shows how many lines were skipped.
- The index records the journal's device, inode, size and nanosecond modification and
  status-change times. Indexing and every page compare them when the file is opened and
  again after reading, by reopening the path without following symlinks (once per index or
  page, not per message). A change fails with "journal changed", since even an append or
  a same-length rewrite can be a rewind. Indexing therefore fails if Freehand writes to the
  journal while it is read; use **Retry**.
- Before resume, the app re-reads `session.json`. It refuses the session if the ID is
  invalid, the cwd changed, any value contains control or format characters, the cwd has a
  `..` component, the cwd or executable is missing, or the executable path contains `=`.
  A `..` is refused because the shell's `cd` resolves it before symlinks while the
  filesystem resolves it after them, so `/a/link/../b` can name two different existing
  folders. Then it takes a
  non-blocking shared `flock` on an existing `.state/session.lock` and releases it at
  once. If Freehand holds that lock during a turn, resume is refused. The probe never
  creates files. Everything is checked again right before launching (the final re-check);
  the click on Resume Here or Resume in Terminal is the confirmation, so there is no dialog.
- `freehand` is found in absolute `PATH` entries, then `~/.local/bin`, `/opt/homebrew/bin`
  and `/usr/local/bin`. `/usr/bin/osascript` runs a constant AppleScript. The cwd,
  executable, `FREEHAND_HOME` and ID are passed as argv and shell-quoted with
  `quoted form of`. Terminal runs
  `cd <cwd> && /usr/bin/env FREEHAND_HOME=<home> <freehand> --resume <id>`.
- The embedded terminal runs no shell. The PTY child is
  `/usr/bin/env -C <cwd> <freehand> --resume <id>`, each value one argv item. `env -C`
  exits 125 instead of running Freehand if it cannot enter the folder; the app's own
  working directory never changes. The child gets the app's environment (PATH,
  credentials and so on) minus variables describing another terminal (`TERM_PROGRAM*`,
  `TERM_SESSION_ID`, `COLORTERM`, `TERMINFO`, `COLUMNS`, `LINES`, `TMUX`, `ITERM_*`,
  `KITTY_*` and similar), with `PWD=<cwd>`, `FREEHAND_HOME=<home>` and
  `TERM=xterm-256color`. Nothing is logged and no input is sent.
- Embedded children: at most one per full session ID, whatever its metadata says now. A
  resume request for a session that already has a tab (running, stopping or ended) only
  shows that tab: no check, no new child, no restart. An ended tab keeps its output until it
  is closed. Only one request is checked, confirmed or handed off at a time; during it the
  sidebar, tabs, Refresh and resume actions are disabled, and the child is spawned only if
  the request is still current, no quit is pending and the ID still has no tab. Children of
  different sessions run concurrently and are never stopped or relaunched by switching.
- Stop… is confirmed for one session ID, pinned in the dialog, and switching is held while
  it is open. SIGTERM goes to that child; SIGKILL follows after 5 s only if the same tab is
  still stopping and SwiftTerm still reports the same positive process ID.
  Exit callbacks find their tab by view identity: a late callback for a closed tab is ignored,
  and an exit never changes the selection or keyboard focus.
- Window close is disabled (the close button and ⌘W) while any child is starting or alive.
  ⌘Q drops a pending check, confirmation or re-check first, then asks once for all running
  children; Stop and Quit stops each, and quitting is answered once, after SwiftTerm has
  reaped the last one. With no running child, ⌘Q does not ask. While a quit is pending,
  nothing is requested, confirmed or spawned. Nothing launches from selection, Refresh,
  focus, view updates or state restoration; only the explicit Resume Here, Resume in Terminal
  and New Session actions start the flow, and no observer re-triggers an old request.
- Stop… and Quit-with-running-children are the only confirmations. Resume, new-session and
  project-list errors, the reason a Quit was refused and short notices are inline bars at the
  top of the detail column (visible with the sidebar collapsed). They never take keyboard
  focus; errors and the quit refusal stay until dismissed or resolved; long text scrolls in a
  bounded height. Informational notices clear themselves after 10 s. The ✕ buttons are not
  focusable, so the keyboard way to dismiss is ⇧⌘D, a window key equivalent bound to the
  existing dismiss action of exactly one bar: the highest-priority dismissible one shown
  (project-list error, then launch error, then notice; never the quit refusal, never with
  nothing to dismiss; plain Escape stays the terminal's). That bar shows a ⇧⌘D hint. Dismissing
  a project-list error this way acknowledges the failure exactly as a click does, so a
  keyboard-only user can release the Quit and window-close guard.
- The final re-check has no side effects. Terminal is opened or the child is
  spawned only afterwards, on the main thread, if the request is still current. Quitting
  before then cancels the request. Resume in Terminal is refused (with the reason shown)
  while any embedded child is alive, so a hand-off and embedded children never overlap.
  While osascript is opening Terminal, the window cannot be closed and quitting waits until
  it has returned. If it failed, the quit is cancelled and the app stays open to show the
  error.

### Projects and new sessions

- Pinned projects: only canonical folder paths, in a `UserDefaults` suite named
  `FreehandWorkspace.Projects`, under the key `pinnedProjectFolders:<FREEHAND_HOME>`.
  Stored values are re-validated on load (absolute, no control characters, deduplicated).
  Unpinning removes a path from that list; nothing on disk is created, changed or deleted.
  Pins are independent of `config.json`: Add Project Folder no longer pins, and hiding keeps
  a pin. The Open panel cannot create folders. Tests use memory storage or a throwaway suite
  that is deleted afterwards.
- Folder snapshot: every `realpath` and `stat` the sidebar and launch flow depend on runs
  off the main thread, into a `FolderSnapshot` (path → lexical form, canonical path, device
  and inode or "not a folder"). Refresh captures every session cwd and pin; pinning captures
  the new path and the existing pins before the pin is stored (pin deduplication compares
  captured canonical paths). Captures carry a start stamp and merge so a later capture wins
  per path: a pin that lands while an older Refresh is still running keeps its result when
  that Refresh commits. So does a pin that started just before a Refresh and was published
  while it ran: the Refresh keeps the existing capture (and its canonical entry) of every
  current pin missing from its own snapshot, and drops captures of paths no longer pinned
  or listed. A pin's "missing" flag comes from its own capture, independent of
  whether a Refresh has seen the path, so pinning a discovered project whose folder is gone
  shows the warning at once. A path never captured is treated as unknown (lexical form only),
  not as missing. The main actor only compares captured values.
- Grouping: each session cwd and pinned path is resolved with `realpath` off the main
  thread at Refresh (a missing folder falls back to a lexical form: absolute, no empty or
  `.` components, no trailing slash). Sessions and pins with the same resolved folder form
  one group, named after its most recent session's project (or the folder name). Names
  shared by several groups get the parent folder name, or the full path if that is shared too.
  Sessions with different `project` values in one folder now share a group.
- `config.json` ([WebProjects.swift](../Sources/FreehandCore/WebProjects.swift)): each
  Refresh (and launch) reads `<FREEHAND_HOME>/config.json` off the main thread with
  `SafeFS.readSmallFile` (no symbolic link, regular file, at most 1 MB) and keeps only
  `web_projects.added` and `.hidden`, Freehand's own project-list rules for its web server.
  Missing or null fields are empty, unknown settings and the `projects` trust map are
  ignored, and entries that are not absolute, control-free paths are skipped. A missing
  file clears both lists. Unreadable or wrongly typed content shows a generic footer warning
  (never the contents) and keeps the last lists read successfully, so a transient error does
  not re-expose hidden folders; on the first read there are none to keep. The paths are
  captured into the Refresh `FolderSnapshot` with session cwds, absolute session `project`
  paths and pins. The catalog order is pins, then session groups by recency, then added
  folders that exist and are not already represented (by canonical folder), newest added
  first; they are not pins. Hidden canonical folders win everywhere: groups, pins (still
  stored; pinning one shows a notice), added folders, search, the preview lookup, the session
  count and header process counts. A session is also hidden when its absolute `project` is a
  hidden folder (a worktree with another cwd); its cwd is still what a resume uses. Open
  terminals are not stopped and stay in the tab strip and footer menu. Refresh never writes.
- Project-list changes ([ProjectSettings.swift](../Sources/FreehandCore/ProjectSettings.swift)),
  only on explicit user action: **Hide Project** (header context menu, at once; on success a
  short self-clearing notice says how to show it again) and **Add Project Folder…** (toolbar and
  empty sidebar, through the Open panel). Hide stores the displayed `project.folder` (the
  captured canonical folder; it may be missing) in lexical form; add requires an existing
  folder and stores its `realpath`. Both refuse relative paths, control characters and `..`.
  Each removes from both lists every string entry naming the same folder (equal lexical form,
  or equal canonical path via `realpath`), then appends the folder once to `hidden` or
  `added`. Freehand 0.1.5 does the same under an exclusive `flock` on the persistent
  `<FREEHAND_HOME>/config.lock`, re-reading `config.json` and `os.replace`-ing a temporary
  file; the app matches that off the main thread: it opens (creating if absent)
  `FREEHAND_HOME`, then `config.lock` (0600, `O_NOFOLLOW`, regular file only) relative to that
  folder, retries a non-blocking `LOCK_EX` 40 times 50 ms apart, then reads `config.json`
  with `O_NOFOLLOW` (regular file, at most 1 MB, size rechecked while reading). Malformed
  JSON (including NaN, a BOM or trailing data), a non-object top level, a `web_projects` that
  is not an object or null, a list that is not an array or null, or a repeated
  `web_projects`, `added` or `hidden` key is refused, never overwritten. The edit is a byte
  splice: only the changed list arrays (or a missing `web_projects`, list or the null being
  replaced) are written, keeping their other items verbatim (non-strings, relative paths),
  and every other byte (other settings, unknown `web_projects` fields, key order, number
  spelling, whitespace) is unchanged. New text follows the top level's indentation, or stays
  on one line for a single-line file. The result must parse with the reader, contain the
  target last in its list and be at most 1 MB. It is written to a private
  `.config.json.<uuid>.tmp` (`O_EXCL`, `O_NOFOLLOW`, 0600) and fsynced; `config.json` is
  checked to be the file that was read (device, inode, size, times; or still absent), then
  renamed over with `renameat` while the lock is held. The temporary file is removed on any
  failure. No change means no write. Errors name the file, never its contents. In the
  store, one change runs at a time. The folder is rechecked under the lock to avoid saving
  a redirected project. After a successful save, Hide applies immediately. Refresh supersedes
  older reads and publishes additions and the full lists together with their folder mappings,
  so hidden aliases stay hidden during a slow Refresh. A failure shows an inline error that
  stays until dismissed and changes neither the file nor the sidebar; no other hide or add
  starts until it is dismissed. Pins, sessions and terminals are never touched.
  `SettingsSaveGuard` holds Quit and window close from before the first suspension through
  the save, or until the user dismisses a failure. Quit must be requested again.
- New session checks (when New Session is clicked and again right before launching): the folder and
  `FREEHAND_HOME` contain no control characters; `FREEHAND_HOME` is absolute and, if it
  exists, a folder; the folder is absolute, has no `..`, exists, and equals its own
  `realpath` (so no symbolic link can redirect it); the executable passes the same checks as
  for resume. The plan includes the folder's device and inode, so a folder replaced at the
  same path between the two checks fails the re-check. The child is
  `/usr/bin/env -C <folder> <freehand>`, each value one argv item, with the same
  environment as a resume (`PWD`, `FREEHAND_HOME`, `TERM`). No `--resume`, `-p`, shell or
  input; trust and sign-in prompts are Freehand's own.
- Freehand 0.1.5 does not report an interactive session's ID when it starts, and the app
  never infers it (not from the newest session or from files). The tab is keyed by a local
  `new-N` that is never shown as a session ID, passed to the CLI or saved. To avoid a second
  writer on the session it may create, the folder is reserved while that child is alive
  (running or stopping): another new session there only shows the existing tab, and an
  embedded resume of any session whose cwd is that folder is refused at request (before any
  check), after the re-check, and in `start`.
- One launch-identity rule (`NewSessionPlan.reserves`) decides both the reservation and which
  sidebar project lists a new-session tab: a path names the launch folder if it equals the
  launch path (as given or in lexical form), if its captured canonical path equals it, or if
  its captured device and inode equal those recorded in the plan at launch. The launch path
  is never reinterpreted through a later mapping. So after the launch folder A is renamed
  and A's path replaced by a link to an unrelated folder B, a Refresh groups the old path
  with B, but B neither lists the tab nor shows it as reserved; B's sessions stay resumable
  and B's New Session starts a new launch there, as the controller decides. Sessions
  recorded at A's path stay reserved (they may be the new session), and so does the renamed
  folder (same inode). A tab whose folder no listed project names is still in the tab strip
  and footer menu. The sidebar compares against the Refresh snapshot; the controller
  captures the requested folder off the main thread when the request is made (a request by
  the exact launch path is answered at once) and the resume folder again with the
  post-confirmation re-check, and compares on return only if the request token is still
  current and no quit is pending. `startNew` compares the plan's own path and identity.
  Tabs that already existed stay reachable; other folders are unaffected. When the child
  ends the reservation ends, the tab stays (ENDED) until closed, and the session list is
  refreshed.

### Activity indicators

- Tab state (LIVE, STOPPING…, ENDED) comes from the controller's own process events. LIVE
  means the process is open, not that a turn is running.
- New output: each terminal registers SwiftTerm 1.99.6's
  `LocalProcessTerminalView.setProcessOutputHandler`, which carries no data. The handler
  only checks a lock-protected flag, armed while the tab is alive, not shown and not already
  marked; it fires at most once per arming, with one hop to the main thread. Each
  notification carries the tab's visibility generation, which starts anew when the tab is
  shown, ends or is closed; a notification from an earlier generation is discarded, so
  output that arrived before the tab was shown cannot mark it after it is hidden again.
  Re-arming on unrelated tab updates keeps the generation. The view is captured weakly and
  the controller finds the tab by view identity, so late notifications for closed, ended or
  now-shown tabs change nothing. Showing a tab clears its mark; closing a tab removes the
  handler. No polling, no history scans, nothing stored.

## Costs

- Listing reads one `session.json` of up to 256 KB and checks the journal's modification
  time for each session folder. It never opens journal contents.
- Selecting a session reads only that journal once, from start to end, with a 64 KB
  buffer. Each line is JSON-parsed and then discarded, so time is proportional to file
  size. The index stores offsets and turn metadata, not message bodies. Lines up
  to 16 MB are parsed individually. Each page reads at most 30 lines by offset and reopens
  the journal path once to recheck the snapshot. Indexing runs off the main
  thread, can be cancelled, and ignores results for a selection that is no longer current.

## Limitations

- Idle Freehand windows are not detected, and the lock probe is best effort. If Freehand
  starts a turn just after the probe, a second writer can still start.
- External resume uses Terminal.app only. Your login shell interprets the typed command.
  With csh or tcsh, a `!` in a path may still trigger history expansion. Paths containing
  format characters such as emoji joiners are refused.
- Embedded terminals use SwiftTerm's defaults: one terminal visible at a time (tabs, no
  split view), no scrollback search, no font or theme settings, and a tab's output is lost
  once it is closed. Tabs are not restored after relaunch. Background terminals keep a
  live PTY and memory each. Freehand's own children (tools) get SIGHUP when it exits; a
  tool that ignores it can outlive a forced stop. If the app crashes, children are not
  stopped by the app.
- Resume in Terminal is unavailable while any embedded Freehand is alive. ⌘Q cancels a
  resume or new session that is still being checked even if you then keep running.
- Without a confirmation dialog, the full command, folder and `FREEHAND_HOME` are no longer
  shown before a launch; the history header shows the session ID and folder, and the terminal
  header shows all three once it runs. A Hide Project click hides at once (undo with Add
  Project Folder…). Journal-refusal messages from `FreehandCore` still say
  "Resume in Terminal…" with the old ellipsis.
- The one-per-session rule covers this app only; the busy check still cannot see an idle
  Freehand for the same session in Terminal or another app.
- A Freehand exit code of 125, 126 or 127 is reported as an `env` or launch problem.
- If Terminal is not running, macOS may open an extra empty window. Automation permission
  must be granted the first time.
- Nothing refreshes automatically. **Refresh** reloads the list and, if the open
  session's journal changed, its preview. Search covers names, IDs and folders, not
  message text.
- Change detection relies on file timestamps. On file systems with coarse timestamps
  (such as HFS+), a same-length rewrite within the same second may go unnoticed.
- Sessions whose cwd contains `..` cannot be resumed from the app.
- New sessions: the folder reservation covers this app only, and only sessions whose cwd
  is exactly that folder. A Freehand that changes folder, or another app, is not covered.
  There is a short window between the re-check and `env -C` where a folder swap is not
  detected. The new session is found only by Refresh after it exits; while it runs, resuming
  any other session in that folder is blocked, even ones that cannot be the new one.
- Activity: "new output" also counts screen redraws, cursor movement and echoed typing;
  it says nothing about whether a turn is running. Output while the window is in the
  background but the tab is shown is not marked. Marks are not kept after relaunch.
- Folder groups, missing-folder warnings and the sidebar's reserved state are computed from
  the last Refresh (or pin); a folder renamed or linked since then shows under its old path
  until the next Refresh. The launch actions capture the folder again, so they can be stricter
  than the sidebar showed until then.
- `config.json` changes made outside the app apply only at Refresh. A symlinked
  `config.json` (or `config.lock`) is refused, with a warning when reading and an inline
  error when hiding or adding, even if Freehand itself follows it. A hidden pin cannot be unpinned from
  the sidebar until the folder is no longer hidden.
- Hide and add: an empty or otherwise invalid `config.json` is never repaired; fix it by
  hand. Alias matching calls `realpath` on list entries while Freehand's lock is held, so a
  stalled volume named in the lists delays Freehand's own saves meanwhile. A writer that
  ignores `config.lock` and changes the file between the read and the rename is detected only
  by its file snapshot (see the timestamp limitation above). New paths are written as UTF-8,
  not `\u` escapes; both are valid JSON. The saved `config.json` is 0600, like Freehand's own
  temporary file. A hidden folder that no longer exists cannot be shown again from the app,
  and paths with `..` cannot be hidden or added. An app crash between creating and renaming
  the temporary file can leave a `.config.json.<uuid>.tmp` in `FREEHAND_HOME`.
- Folder captures run in background tasks that cannot be interrupted: a request whose
  capture stalls on an unresponsive volume stays busy until it returns, though the window
  stays responsive and Quit drops it.
- Not yet measured with large real journals or against Freehand's own `/resume`.

## Tests

`swift test` runs `FreehandCoreTests` (synthetic sessions, including the exact embedded
argv and environment) and `FreehandWorkspaceTests`. The latter drives `ResumeController`
with stubbed checks (cancel, preflight failure, change after confirmation, duplicate
requests, Terminal destination, quitting during the re-check after confirmation and while
the Terminal hand-off is still running: success approves the quit, failure cancels it and
keeps the error, and failure without a quit sends no reply) and runs real PTY children through `/usr/bin/env -C` with a
synthetic `freehand` script: folder, environment and argv, no input sent, a missing folder
failing closed, and Stop with SIGKILL escalation while a quit waits. Concurrency tests run
two simultaneous children of different sessions: switching with focus following the shown
view (via the same container the UI uses), deduplication by session ID (repeat request,
same ID with another folder and title, direct spawn), input reaching a background PTY, a
background natural exit that leaves the selection, focus and the sibling alone, an ended
tab shown again without restart, a pinned Stop of one child while the other runs, refusal
of Terminal while children live, and quit with two children (decline keeps both; confirm
stops both, drops a pending check, starts nothing while draining, answers once after both
are reaped and restores the window guard).

Project and new-session tests: `ProjectTests` covers lexical and `realpath` folders, folder
identity through a link, pin storage (scoped by `FREEHAND_HOME`, deduplicated by alias,
sanitized on load, in memory and in a throwaway `UserDefaults` suite), the catalog (merged
aliases, pinned first, empty and missing pins, same-name disambiguation, filtering), the
exact bare argv and environment, and refusals (control characters, relative, missing, file,
`..`, link or non-canonical path, bad home or executable, replaced folder). `NewSessionTests`
runs real PTYs: a bare launch in the confirmed folder (argv count 0, `PWD`, physical folder,
`FREEHAND_HOME`, `TERM`, no stale terminal variables, a tty, no input) under `new-1`, then
`new-2` after it exits; a live new session beside a retained resumed tab, with duplicate
new-session requests by path and alias, refused resumes (path and alias, request and direct
start) before any check, another folder unaffected, background-output marks set, cleared on
showing and never set while shown or ended, a pinned stop, release on exit, and late
callbacks after close; folder replaced, linked or removed after confirmation launching
nothing; quit listing and stopping a new session with a resumed one while dropping a pending
new-session check; and `SessionStore` pins with injected storage. Regression tests cover a
launch folder renamed and its path relinked to an unrelated folder (sidebar membership and
reservation agree with the controller), pinning a discovered missing folder after Refresh
(flagged at once, cleared once it exists), stalled folder captures (the main actor stays
responsive, no check runs before the capture, quit drops the request, a pin capture
survives an older Refresh), pins started before a Refresh and committed while it waits
(their folder identity, missing state and order survive it; an unpinned alias capture does
not), and an output notification queued before a show-and-hide
(discarded) versus one pending across an unrelated tab update (kept). `ProjectTests` also
covers snapshot merging by stamp and the launch-identity rule. `WebProjectsTests` covers
`config.json` parsing (null and unknown fields, trust map, invalid entries and types), a
bounded read that refuses links and non-regular files and creates nothing, catalog order,
alias deduplication, hidden precedence over pins, sessions, worktree projects and search,
and `SessionStore` refreshes with a synthetic file: added and missing folders, a hidden pin,
a broken file keeping the last lists with a warning, removal, and an added folder alone
filling an otherwise empty sidebar. `ProjectSettingsTests` uses only disposable homes and
synthetic `config.json` files: hide and add moving a folder between the lists (aliases,
trailing slashes, duplicates) with every other byte of an indented file unchanged (other
settings, unknown fields, key order, number spelling, skipped entries), no write when nothing
changes, a fresh home and file being created, null and missing sections and lists,
single-line files and escaped keys, refusal without change of malformed, wrongly typed,
duplicated, symlinked, non-regular and oversized files (also an output over 1 MB) and of a
symlinked lock, invalid targets refused before anything is created, a held `config.lock`
(refused unchanged, then retried after release), concurrent changes serialized without loss,
and `SessionStore`: no change before the first read, the sidebar changing only after a
save, pins and sessions kept, add not pinning, a failure changing nothing with an error that
omits the contents and blocks further saves until dismissed, one save at a time, and a Refresh
that read the file before a save not overwriting it.

`DirectLaunchTests` covers the one-click actions: a direct embedded resume and a direct new
session (real PTYs) each run the preflight and the final re-check and start exactly one
child, repeated clicks while checking are ignored, and later clicks only show the existing
(live or ended) tab; a direct Resume in Terminal opens Terminal once after the re-check;
preflight failures skip the re-check, re-check failures or changes launch nothing, and both
leave an error and an idle controller; quitting during either check of either destination
cancels it with nothing launched; Hide Project sets a restore notice (wording for a missing
folder too) and none on add or failure.

Waits poll for process-driven conditions, not fixed delays, except a short
pause before checking that a superseded Refresh was discarded and a delayed lock release. A
launch failure reported by SwiftTerm itself (fork failure), the Open panel and the SwiftUI
views themselves (tab strip, sidebar rows and headers, context menu, inline notices, the Stop
and Quit alerts) are not exercised.

## Next decision

Is project navigation useful even if [web replay improves](https://github.com/microsoft/FreeHand/pull/484)?
Compare finding an older answer against Freehand's `/resume` and web interfaces, and
time indexing for the largest real journals.

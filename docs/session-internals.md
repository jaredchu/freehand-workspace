# Session internals

Reference for changes to local History, projects and embedded terminals.
See [project context](context.md) for priorities and [verification](verification.md)
for dated checks. Release-specific observations describe the builds named.

## Code map

Local mode browses paged histories, resumes sessions in embedded tabs or Terminal.app,
and starts new sessions in project folders. Multiple tabs can run concurrently;
only one Freehand tab is visible. Sidebar search (⌘F) matches metadata, not message text.
[History Find](guide.md#find-in-conversation) (⌥⌘F) searches visible messages
within one selected conversation.
See [limitations](#limitations) before interpreting results.

- `--demo` in [Workspace.swift](../Sources/FreehandWorkspace/Workspace.swift)
  shows four generated sessions and [fictional schedules](../tickets/014-schedules-demo.md).
  It never reads or launches Freehand.
- Local mode (default) is in
  [LocalWorkspace.swift](../Sources/FreehandWorkspace/LocalWorkspace.swift). It uses
  `FreehandCore`, a library with no UI that is covered by tests with synthetic fixtures:
  - [Sessions.swift](../Sources/FreehandCore/Sessions.swift): finding sessions, grouping
    them by project and choosing titles
  - [SessionRename.swift](../Sources/FreehandCore/SessionRename.swift): explicit
    title edits of listed sessions, using Freehand's shared metadata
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
  separate: each is keyed by the full session ID, has a unique run `serial`, owns its
  SwiftTerm view and PTY, and goes running → (stopping) → removed when the child is reaped
  (current source; v0.2.0 kept it ENDED until closed). The controller is owned by the app,
  not by a view, so navigation, preview views and switching cannot drop, restart or
  duplicate a child. New sessions use the same serialized flow (checkingNew → confirmingNew
  → launchingNew → new tab) and the same lifecycle, under a local tab ID `new-N` that never
  changes; after exit only a view-less `FinishingSession` remains for its final looks.
  Each tab also carries a "new output while not shown" flag and, separately, a turn state
  (running, finished unread, pending question) from
  [TurnActivity.swift](../Sources/FreehandWorkspace/TurnActivity.swift).
  [Activity.swift](../Sources/FreehandWorkspace/Activity.swift) builds the toolbar
  Activity menu from the tabs and project shells.
- [FocusMode.swift](../Sources/FreehandWorkspace/FocusMode.swift) holds the pure
  sidebar filter for [Focus Mode](context.md#feature-backlog) and section paging.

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

- Browsing is read-only. **Hide Project** (no confirmation dialog) and **Add Project
  Folder…** are the only actions that change Freehand's `web_projects` in `config.json`.
  [Pins](#projects-and-new-sessions) live in app preferences. Browsing is local. In
  [Ask Freehand](../tickets/021-ask-freehand.md), explicit **Send to OpenAI**
  sends reviewed text via a helper using the active Freehand ChatGPT login.
  No persistent investigation history.
  Session folders, `session.json`, `log/` and `journal.jsonl` are opened with
  `O_NOFOLLOW`, so symlinks there are refused. Malformed, mismatched or relative-cwd
  sessions are skipped and counted in the sidebar footer.
- **Delete…** confirms the saved row’s title and full ID, not a live
  tab or inferred selection. [SessionTrash](../Sources/FreehandCore/SessionTrash.swift)
  rechecks folder, metadata and journal snapshots and holds both Freehand’s
  turn lock and the metadata lock across an exclusive same-volume move to
  `trash/<id>`. It updates `.trashed-at` for Freehand GC. No overwrite, purge,
  copy fallback or changes to Scheduler. A failed attempt can leave a lock file,
  marker or empty Trash folder. Idle external clients and concurrent changes by
  non-cooperating writers can’t be ruled out. All embedded Freehand tabs must
  exit first: `/new` and cross-project `/resume` can change the active session
  without updating its tab ID. A session containing its recorded working or
  project folder is refused. `RENAME_EXCL | RENAME_NOFOLLOW_ANY` was tested on
  macOS 27, not macOS 14; an unsupported move fails closed. While moving,
  launches and quit are blocked. Success drops only the matching selection and history pin and
  supersedes any in-flight catalog scan. Checks use disposable profiles only.
- **Rename…** edits only the selected sidebar record's top-level `title` in
  `session.json`. The inferred association between a tab and a session is never
  the source of write authority. A background save checks the original ID, cwd,
  project, interactive flag and title, preserves other bytes, and rechecks the
  directory and file snapshot before atomic replacement. A failed save holds
  the quit guard until dismissed. A successful save refreshes the catalog and
  matching tabs, retaining the history page on title-only edits. A pre-save scan
  cannot restore the old title or widen an ended tab's candidate set.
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
  `TERM=xterm-256color`. Embedded Freehand also appends `~/.local/bin` to `PATH`
  when absent (see [command lookup](#command-lookup)). Nothing is logged and no input is sent.
- Embedded children: at most one per full session ID, whatever its metadata says now. A
  resume request for a session that already has a tab (running or stopping) only
  shows that tab: no check, no new child, no restart. In current source a tab is removed,
  and its output released, as soon as its child is reaped, so Resume Here is available
  again at once and still runs both checks. Only one request is checked, confirmed or
  handed off at a time; during it the sidebar, Activity, Refresh and resume actions are
  disabled, and the child is spawned only if
  the request is still current, no quit is pending and the ID still has no tab. Children of
  different sessions run concurrently and are never stopped or relaunched by switching.
- Stop… is confirmed for one session ID, pinned in the dialog, and switching is held while
  it is open. SIGTERM goes to that child; SIGKILL follows after 5 s only if the same tab is
  still stopping and SwiftTerm still reports the same positive process ID.
  Exit callbacks find their tab by view identity, and sync results and shells by run
  serial: a late callback or result for an ended run is ignored, also after a fast relaunch
  of the same session ID. A background exit never changes the selection or keyboard focus.
  A foreground exit returns to that conversation's History (`ExitReturn`), which any
  navigation cancels; a new session's return waits for its final looks and a reloaded list
  and shows only a unique, confirmed, visible match in its launch folder. An exit that was
  not asked for (nonzero status, signal or launch failure; not Stop or Quit) sets an inline
  `ExitFailure`, cleared by dismissal or a new run of the same tab ID.
- Window close is disabled (the close button and ⌘W) while any child is starting or alive.
  ⌘Q drops a pending check, confirmation or re-check first, then asks once for all running
  children; Stop and Quit stops each, and quitting is answered once, after SwiftTerm has
  reaped the last one. With no running child, ⌘Q does not ask. While a quit is pending,
  nothing is requested, confirmed or spawned. Nothing launches from selection, Refresh,
  focus, view updates or state restoration; only explicit Resume Here (including a
  Reopen previous choice), Resume in Terminal and New Session actions start the flow.
- [PreviousSessions](../Sources/FreehandWorkspace/PreviousSessions.swift) records
  running resumed tabs just after quit confirmation and before teardown. The
  `FreehandWorkspace.PreviousSessions` defaults suite holds IDs, cwd and folder
  device/inode per home. No titles or inferred identities are stored. The menu
  resolves current visible entries only after a successful catalog and config read.
  Reopening rechecks the catalog at click and commit and requires the original
  folder identity at both launch checks. The offer is not a stored launch plan.
- Stopping a child or quitting with live children requires confirmation. Resume, new-session and
  project-list errors, the reason a Quit was refused and short notices are inline bars at the
  top of the detail column (visible with the sidebar collapsed). They never take keyboard
  focus; errors and the quit refusal stay until dismissed or resolved; long text scrolls in a
  bounded height. Informational notices clear themselves after 10 s. The ✕ buttons are not
  focusable, so the keyboard way to dismiss is ⇧⌘D, a window key equivalent bound to the
  existing dismiss action of exactly one bar: the highest-priority dismissible one shown
  (project-list error, then launch error, then exit failure, then notice; never the quit refusal, never with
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

### Command lookup

Build 16 (December 21). On macOS, Workspace
could find Freehand 0.1.6 in `~/.local/bin` even when its child login shell
could not find the same command or companion tools. New and resumed embedded
Freehand sessions now append that directory to PATH if absent, preserving
existing entries first. An unset or empty PATH starts with system folders.
This does not change Project Terminal or shell profiles.
Recheck without the addition in two fresh Finder-launched sessions after
launcher changes; remove it if both already find the intended tools.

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
  terminals are not stopped and stay in Activity (v0.2.0: the tab strip and footer menu),
  which never shows their paths. Refresh never writes.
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
- Freehand 0.1.5 creates `session.json` after any trust prompt, before the first
  message, and can set the title later. Its own `all_sessions()` list skips empty
  sessions. The interactive CLI does not report a session ID at launch. The tab
  keeps a local `new-N` key that is never shown as a session ID, passed to the CLI
  or saved. To avoid a second
  writer on the session it may create, the folder is reserved while that child is alive
  (running or stopping): another new session there only shows the existing tab, and an
  embedded resume of any session whose cwd is that folder is refused at request (before any
  check), after the re-check, and in `start`.
- `NewSessionPlan.reserves` determines reservations and membership in the
  project's new-tab list. It matches the launch path as given or in lexical
  form, a captured canonical path equal to that path, or the device and inode
  captured at launch. The original path is not reinterpreted through a later
  mapping. If folder A is renamed and replaced by a link to B, a refresh may
  group saved rows from A under B. For both row status and navigation, the
  sidebar checks the captured **project folder** before using a new tab's
  discovered ID. The saved row under B opens history, not A's terminal. The
  renamed A keeps its own tab row if listed. The reservation still covers
  sessions at the original launch path and the renamed
  folder (same inode). A tab whose folder no listed project names is still in Activity.
  The sidebar compares against the Refresh snapshot; the controller
  captures the requested folder off the main thread when the request is made (a request by
  the exact launch path is answered at once) and the resume folder again with the
  post-confirmation re-check, and compares on return only if the request token is still
  current and no quit is pending. `startNew` compares the plan's own path and identity.
  Tabs that already existed stay reachable; other folders are unaffected. When the child
  ends the reservation ends, the tab is removed (v0.2.0: kept ENDED until closed), and the
  session list is refreshed.

### New-session sync

- Before the final folder re-check, Workspace snapshots session folder names off
  the main thread. If this fails, the tab stays separate.
  [SessionSync.swift](../Sources/FreehandWorkspace/SessionSync.swift) polls about
  once a second, ignoring old IDs, other folders and non-interactive jobs. It reads
  at most 50 new candidates per pass. No writes to Freehand or terminal scraping.
- After exit, the first successful directory listing limits subsequent scans to
  those candidates. An incomplete scan can retry, up to ten scans in total, kept by a
  view-less `FinishingSession` (v0.2.0: while the ended tab stayed open). The looks are
  confirmed only when the last one is complete and current; running out, or a later
  same-folder launch without a baseline, ends them unconfirmed, and a foreground return
  then shows no conversation. A later launch in the same folder further limits the IDs
  to those present before that launch. A different folder imposes no cutoff.
  An external session or `/new` before the first listing may still be ambiguous.
- The store compares the committed catalog (including hidden sessions) with the
  matches reported by the sync controller, ignoring journal timestamps. If a
  match is missing or stale it retries after 1, 2, 4, 8 and 16 seconds, stopping
  when the catalog catches up. A sync change during a slow reload queues one
  follow-up rather than cancelling that reload. A permanently unreadable file
  can outlast recovery; use **Refresh** after the file becomes readable.
- The sidebar puts new tabs first under their project, newest first, outside the
  saved-session page limit. A unique new interactive session in that folder replaces
  its placeholder, keeping a single row with the title and terminal status. This is
  a display match, not proof of ownership. A concurrent external session can look
  like the only match before this tab creates one. Multiple matches (including
  `/new`) clear the match even when another candidate is unreadable. A partial
  write can delay the first match. The folder reservation is unchanged.
- If a metadata rewrite temporarily removes a discovered session from the
  catalog, its cached row uses the same `LocalSession.matches` predicate as a
  saved row. Clearing search restores it without duplicating a recovered row.
  A tab with no session ID yet keeps its placeholder under a listed project.
  The query does not change the project's live count or the active terminal.
- The sidebar follows the selected new tab's visible match in its launch
  folder. It observes the match itself, so changing only a parent project's
  visibility updates the header's **History** side (v0.2.0: **Back to History**)
  even if session metadata is unchanged. A background match does not change the
  selection. Tabs remain accessible from Activity even when hidden from project
  rows and counts.
- A new tab can retain its discovered session during a metadata rewrite. The
  store tracks the working folder and absolute parent project of these matches
  separately from readable catalog entries. It resolves new paths off the main
  thread and captures them again on each refresh. With hidden projects, it
  withholds the tab's row and live count until its paths have been checked.
  A late result cannot overwrite a newer refresh. See the
  [sync regression checks](first-release.md#session-sync-review).
- December 16: in disposable populated and empty projects, the native sidebar
  picked up metadata written by Freehand 0.1.5's `session.create` before any
  messages. Two title updates appeared without Refresh, with one row remaining
  after exit. The test used a synthetic terminal child calling Freehand's local
  metadata functions, not a signed-in model session. Separate native checks covered
  rapid relaunch, hidden projects, ambiguous matches with an incomplete folder,
  returning to history and preserving another selection.

### Activity indicators

- A single blue arrow in the sidebar tree gutter marks the displayed session.
  A shown terminal takes precedence over the saved history selection, including
  before a new session has an ID. Each session row and project header shows at
  most one status glyph. Background output remains a separate flag, described
  in Activity, the session status tooltip and the spoken label, not a second dot.
- Saved rows without a live tab can show one Scheduler outcome instead.
  Every ten seconds the local view checks installed Scheduler LaunchAgents
  for the current profile and reads default run ledgers off the main thread.
  Only a unique scheduled session ID qualifies. No report or error text is
  selected. From December 22 in source, visible running and unreviewed saved
  sessions join Focus and Activity unless a matching terminal takes priority.
  The two menus ignore search and pagination but exclude hidden scheduled rows.
  Failures and interruptions appear under Needs Attention; ⇧⌘U merges successful
  results by finish (or start) with live unread turns by first observation.
  Opening a scheduled entry reloads its latest History, never a terminal.
  Viewing that current page in the key window or explicitly marking a result
  reviewed removes it from both lists. Bulk review confirms a snapshot and
  rechecks membership and run identity. Existing completed receipts still work.
  No changes to process counts, Dock badges, notifications or Scheduler.
- December 22 verification: all 236 Swift tests passed (179 Workspace, 57 Core).
  An isolated SwiftUI window with four synthetic projects and no local terminals
  showed three focused rows. Sending the unread jump then choosing a failed run
  through the command handlers left two then one, with History visible. A stale
  choice left that selection alone. Separate fixtures clicked Cancel and Mark
  as Reviewed in the bulk alert (three entries kept, then only the running job)
  and saw three scheduled entries appear on the next poll after starting with
  no Scheduler records. These checks did not click the menus. Review follow-up:
  empty or failed History offers explicit review, scheduled counts do not mask
  live new output and a blank folder name cannot expose the path in Activity.
- Each live session has one `TerminalStatus`, used by Activity, sidebar rows and
  project headers: STOPPING… from the controller's own process events; otherwise
  WAITING or QUESTION when a prompt is detected, RUNNING while a turn is seen,
  UNREAD when one finished unseen, else LIVE (process open,
  no turn seen). ENDED remains only as the empty summary state; v0.2.0 showed it on
  retained ended tabs.
- [QuestionPrompt](../Sources/FreehandWorkspace/QuestionPrompt.swift) recognizes the
  active Freehand 0.2.0 `InputArea` banner, not tool calls in History. The CLI keeps
  requests in memory. A blocking request holds the turn lock (WAITING); an
  asynchronous one can outlast it (QUESTION). On the existing turn poll after
  output, inspect up to 32 rows above the live cursor off the main thread, not
  the scrolled viewport. Match a bold diamond heading and F2 or F3 hint above
  the input rule. Retain only the kind. Selection clears unread, not a question;
  Freehand handles answers and skips. Project headers prioritize waiting, then
  other questions. Both statuses stay in Focus. Counts are sessions, not requests.
- December 28: all 241 Swift tests passed, including synthetic SwiftTerm and
  real-PTY [question tests](../Tests/FreehandWorkspaceTests/TurnActivityTests.swift).
  An isolated replay of the installed 0.2.0 input renderer with synthetic requests
  at 80×24 showed WAITING before and during F2 editing, QUESTION after the first
  F3 skip, then no badge after the last skip. The same four states passed for
  each width from 36 to 70 columns. No provider or real prompts used. Independent
  source review passed. A partial redraw can briefly hide the badge.
- Activity (current source, not v0.2.0): the toolbar control sits in the window's top
  control bar, above the sidebar or, when it is collapsed, above the detail pane, and is
  hidden while empty. Its label fits the width (full counts, status glyphs with
  counts, icon). Live entries: Questions (blocking first), then unread conversations
  in unread order, then working, idle and
  stopping in opening order, then live project shells (with or without their Freehand),
  counted separately. Identical project and title get the last six characters of the
  session ID (extended to time and suffix, then the full ID, when those collide) or an
  ordinal; labels hold no paths. **shown** reflects the panes actually displayed.
  Building the menu has no side effects; choosing (`ResumeController.choose`) validates
  the entry first, uses the same selection path as the sidebar, requests keyboard focus
  once and never launches. The Workspace menu has the same entries.
- [Unread alerts](../Sources/FreehandWorkspace/UnreadAlerts.swift) use the same
  unread turn state for the Dock count, oldest-first queue and notifications.
  The controller reconciles the queue on terminal changes; a newly unread turn
  can generate one alert. A question alone cannot. With a pending question,
  an unseen finish still counts and appears once under Unread with both labels;
  viewing the terminal returns an outstanding prompt to Questions. The Workspace menu routes ⇧⌘U through the window's
  normal tab selection path or scheduled History. Notification permission is requested only on opt-in
  in the bundled app; the preference is app-wide. macOS receives only a fixed
  heading and bounded project and tab titles, never terminal output. The bare
  SwiftPM executable does not access `UNUserNotificationCenter.current()`.
- Turns: Freehand 0.1.5 and 0.2.0 `Agent.submit` runs each turn inside
  `open(<session>/.state/session.lock)` with `flock(LOCK_EX|LOCK_NB)` and closes the file
  before printing its final summary. Freehand prints no bell and reports no new session ID,
  so the app watches that open file in its own children. While at least one tab's process is
  running (not stopping or ended), one polling task runs a round every 0.5 s; rounds never
  overlap and polling stops with the last running tab. Each round, on the main actor, takes
  each running tab whose SwiftTerm process is running with a positive pid; off the main actor
  it resolves the tab's `FREEHAND_HOME/sessions` (lexical, through the resolved home, and
  resolved itself) and calls `TurnProbe.sample`: `proc_pidinfo(PROC_PIDTBSDINFO)` must show
  `pbi_ppid == getpid()` (before and after listing), `PROC_PIDLISTFDS` (at most 4096
  descriptors, else unknown), then `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)` for vnode
  descriptors only, matching exactly `<root>/<valid session ID>/.state/session.lock` byte for
  byte. Any failure is `unknown`. No other process is enumerated or inspected, no file is
  opened, read or locked, nothing is logged, and only held/released/unknown is returned. Any
  valid session ID counts, so `/new` within a tab still works; the ID is never used to bind
  or guess a session.
- `TurnActivity` (pure): `held` → running; the first `released` → settling (still shown as
  RUNNING); a second `released` → finished; `unknown` changes nothing. A finish is unread
  unless the Freehand view was attended (visible in the active key window) when either released sample
  was taken, at apply time, or acknowledged in between. Showing the tab (selection, or the app
  becoming active with it selected) clears unread. Stop and exit reset the state, so neither
  is ever a completion, and the second sample means a child closing its files while it exits
  ends the tab before a finish is confirmed. Results are applied only if the tab still has
  the same ID, view and pid and is still running, and only when the state changed, so late
  results for closed, stopped, ended or replaced tabs do nothing.
- New output: each terminal registers SwiftTerm 1.99.6's
  `LocalProcessTerminalView.setProcessOutputHandler`, which carries no data. The handler
  flags the prompt for rechecking and checks a lock-protected output flag,
  armed while the tab is alive, not shown and not already
  marked; it fires at most once per arming, with one hop to the main thread. Each
  notification carries the tab's visibility generation, which starts anew when the tab is
  shown, ends or is closed; a notification from an earlier generation is discarded, so
  output that arrived before the tab was shown cannot mark it after it is hidden again.
  Re-arming on unrelated tab updates keeps the generation. The view is captured weakly and
  the controller finds the tab by view identity, so late notifications for closed, ended or
  now-shown tabs change nothing. Showing a tab clears its mark; closing a tab removes the
  handler. The output mark itself needs no polling or history scans.

### Focus and selection

- Original FW-011 decision (extended for [scheduled work and questions](#activity-indicators)): a sidebar-only filter. A neutral filter icon (filled when on) at
  the bottom right of the sidebar and ⇧⌘F list only rows whose status is LIVE, RUNNING or UNREAD, using
  each row's own lookup (`tab(forSession:in:)`; a placeholder uses its tab).
  STOPPING…, History only, shells and empty or pinned-only projects are omitted.
  All matches are listed in order without paging. The filter runs after
  `NewSessionRows.split`, so search, hidden aliases and new-session membership
  are unchanged. The catalog, tabs and FW-008/FW-009 lifecycle are untouched.
- Decision: the preference is `FreehandWorkspace.FocusMode` in the app's
  standard defaults (`@AppStorage`), off by default; never `config.json`.
- Decision: while Focus Mode is on, nil List selection writes are ignored, so a
  removed row (toggle, exit, search) never clears the detail. The detail still
  reads the unfiltered catalog, so History with Resume Here stays after Ctrl+D
  on the last conversation. Nil writes with Focus Mode off are unchanged.
- Decision (review fix F1): the inline rename field lives directly above the
  sidebar List, outside `.id(focusMode)`, with the original snapshot and draft
  held by `LocalWorkspace`. A row leaving the focused list (a background exit)
  or a ⇧⌘F toggle keeps the edit. Return, Escape and focus loss behave as before,
  and nothing saves implicitly. The List keeps `.id(focusMode)`. Ignore echoed
  selection writes when replacing the table: reselecting the same terminal
  can otherwise steal editor focus or reopen Live over History. Native checks
  verified draft retention, Escape, explicit save to the original session and
  keeping a live terminal’s History open across both toggles.

### Terminal input

[Finder drops](guide.md#drop-files-into-chat) register only on a live Freehand
terminal, never Project Terminal. [ChatFileDrop](../Sources/FreehandWorkspace/ChatFileDrop.swift)
validates up to 32 local file URLs together, resolving Finder references to
paths without reading file contents. Refuse
control characters, ambiguous quoting, placeholder tokens and image-like
prefixes that could attach a different file. Recheck the selected running
view and bracketed paste, focus the target and paste each quoted path separately
without Return. Freehand decides whether to attach an image. Like Paste, a
drop targets the current Freehand input, not necessarily a new chat message.

December 28: 247 Swift tests passed, including [private pasteboard tests](../Tests/FreehandWorkspaceTests/TerminalPasteTests.swift)
and [AppKit drag callbacks with real PTYs](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift)
using a synthetic drag. Regression tests include real temporary file references,
an apostrophe followed by a combining mark and quoted image names inside a
document path. An offline Freehand 0.2.0 input editor check with a
synthetic Markdown file, directory and PNG kept the first two paths as text,
created one image placeholder and left the draft unsent. No model call.

[Smart Paste](guide.md#paste-an-image) is a separate source-only follow-up.
The focused live `FreehandTerminalView` checks advertised clipboard types only
on Paste. For PNG/TIFF without plain text or file URL it sends Control-V, not
image bytes or Return. Other pastes go to SwiftTerm. Freehand 0.1.5 handles
reading the clipboard and attaching the image. All 158 tests passed (112
Workspace, 46 Core), including [private pasteboard checks](../Tests/FreehandWorkspaceTests/TerminalPasteTests.swift).
Native ⌘V tests used the real Freehand input editor with a simulated clipboard
read, verifying PNG, TIFF conversion, multiline and mixed text, explicit ⌃V
and an intact unsent draft. No model call or live clipboard access.

[Shift+Return](guide.md#embedded-terminal) is also complete in source. SwiftTerm
1.99.6 does not expose `keyDown` for overriding. While attached, `TerminalContainer`
uses an app-local key monitor to send Control-J (Freehand 0.1.5's newline) for
Shift+Return or Shift+keypad Enter in the focused live terminal only. Originally
it skipped all marked text. Revisit if SwiftTerm exposes a key hook or natively
sends a distinct Shift+Return understood by Freehand. All 160 original tests
passed (114 Workspace, 46 Core), including [key routing](../Tests/FreehandWorkspaceTests/TerminalKeyboardTests.swift).
A native Freehand prompt fixture verified both keys, Option+Return, plain Return
submission, other-control focus and switching to History and back.

**Vietnamese input (December 23, after Build 17):** Apple’s
Vietnamese input methods can keep the last word marked. Shift+Return now
clears that preview and sends the word with Control-J. Other input methods
retain control during composition. The keyboard tests use synthetic marked
text and check exact UTF-8 bytes. All 238 tests and independent source review
passed. A Freehand 0.1.6 prompt fixture kept both lines together with composed
and decomposed accents. The owner confirmed Shift+Return worked with Vietnamese
input in the separate debug app. Physical keypad Enter was not separately confirmed.

### Links

- [ResultLinks.swift](../Sources/FreehandWorkspace/ResultLinks.swift) now requires
  Command-click in the live terminal, History and pinned History. This replaces
  plain web clicks and the History menu's open action. Only checked HTTP(S)
  URLs can open in a browser: nonempty host, no credentials, whitespace, control
  or format characters or backslashes. The source limit is 2,048 UTF-8 bytes
  before percent encoding. Copies also refuse control characters.
- SwiftTerm 1.99.6 with `.hover` consumed releases over links when the child
  owned the drag. Freehand 0.1.5 copies selected text on mouse-up, so merely
  ignoring a link in `requestOpenLink` lost the copy. `FreehandTerminalView`
  now uses `.hoverWithModifier` and tracks drags. Only a deliberate Command
  or Option click gets SwiftTerm's Command activation flag. The original
  modifiers decide open vs copy. Freehand receives drag releases exactly once;
  Workspace doesn't duplicate auto-copy. Recheck the modifier workaround when
  SwiftTerm distinguishes mouse-reported drags and supports Option activation.
- [FileLocations](../Sources/FreehandWorkspace/FileLocations.swift) maps absolute,
  home-relative, session-relative and local file URLs to Finder selections.
  Parsing uses the originating launch or History cwd, not the active tab's folder.
  No filesystem checks while rendering or hovering. Only a Command-click checks
  existence off the main thread; missing paths beep. Never execute the file.
- Selectable assistant text keeps its source characters and highlight ranges.
  Only links detected in that message are eligible for opening. Scanner limits:
  200 web/file references per message, 50 distinct **Copy Link** entries. Skip
  truncated URLs and Markdown URL labels. Keep the prior selection-editor
  cleanup on ignored clicks as well as opens so the next click works.
- All 163 tests passed (117 Workspace, 46 Core). Native checks intercepted
  browser and Finder actions and used a private pasteboard: 24 passed, covering
  plain and Command-click, terminal Option-copy, OSC 8, wrapped URLs, drag
  selection, selectable History and identical relative paths in separate folders.
- After the selection fix, all 164 Swift tests passed (118 Workspace, 46 Core).
  A native Freehand log fixture reproduced five missed copies before the fix.
  All six cases then copied the exact selection once, including partial and
  reverse drags and Command held on release. The 24 click checks passed again.

## Costs

- Listing reads one `session.json` of up to 256 KB and checks the journal's modification
  time for each session folder. It never opens journal contents.
- Selecting a session reads only that journal once, from start to end, with a 64 KB
  buffer. Each line is JSON-parsed and then discarded, so time is proportional to file
  size. The index stores offsets and turn metadata, not message bodies. Lines up
  to 16 MB are parsed individually. Each page reads at most 30 lines by offset and reopens
  the journal path once to recheck the snapshot. Indexing runs off the main
  thread, can be cancelled, and ignores results for a selection that is no longer current.
- [JournalSearch](../Sources/FreehandCore/JournalSearch.swift) scans the visible
  journal entries off the main thread on Return, in batches of 30. It holds
  cumulative match counts by message, not a second copy of the conversation.
  [HistoryFind](../Sources/FreehandWorkspace/HistoryFind.swift) maps occurrences
  to newest-first pages, revalidates the snapshot by rereading the destination
  page, and highlights the original text without replacing URL attributes.
  Query changes and manual navigation invalidate pending results. No persistent
  index, full-text search across projects or terminal scrollback search.

- [Prompt outline](../Sources/FreehandWorkspace/PromptOutline.swift) uses
  binary search on the existing post-rewind turn numbers. Only the first
  non-queued user entry starts a turn. A lazy stack requests previews one
  row at a time from a background actor. Jumps verify the destination page
  before replacing History. The lazy stack avoided the table delegate warning
  observed on outline opening; the separate rapid-relaunch check is still open.

- [Pinned history](../Sources/FreehandWorkspace/PinnedHistory.swift) retains one
  bounded page, its file snapshot and initial reading position, not the full
  index or a second terminal. The pane keeps its identity across terminal
  switches and collapses below 700 points of detail width. A title change alone
  is allowed. A missing, ambiguous or hidden catalog entry removes the pin;
  journal checks at pin, terminal selection and Refresh run off the main thread.
  No substitute page is loaded.

## Limitations

- Idle Freehand windows are not detected, and the lock probe is best effort. If Freehand
  starts a turn just after the probe, a second writer can still start.
- External resume uses Terminal.app only. Your login shell interprets the typed command.
  With csh or tcsh, a `!` in a path may still trigger history expansion. Paths containing
  format characters such as emoji joiners are refused.
- One Freehand terminal is shown at a time, optionally paired with a
  [project shell](guide.md#project-terminal) or read-only history page. There
  is no scrollback search, font-family picker or theme selector. The Freehand
  terminal's output is lost as soon as Freehand exits (v0.2.0: once its ended tab was closed); saved History keeps
  the conversation, not tool output drawn only in the terminal. A project shell whose
  Freehand exited can only be shown alone, not beside a later run. [Reopening](guide.md#reopen-previous-sessions) is manual and
  starts a new process, not a restored terminal. Background terminals keep a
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
- Outside new-session sync, the list reloads at startup, after a successful
  project-list save and whenever an embedded Freehand exits (v0.2.0: when a
  new-session child exited and on **Back to History**).
  Use **Refresh** for external changes; it also reloads a changed open preview.
  Automatic reloads (exits, sync, saves) keep an open preview even if its journal
  changed (current source); paging such a preview may then report "journal changed".
- Change detection relies on file timestamps. On file systems with coarse timestamps
  (such as HFS+), a same-length rewrite within the same second may go unnoticed.
- Renames: Freehand 0.1.5 `session.set_title` does not share Workspace's file
  lock. A concurrent writer between the last snapshot check and replacement,
  or writing afterwards, can still win or lose an edit. Avoid simultaneous
  changes. The 256 KB metadata limit also applies after editing.
- Sessions whose cwd contains `..` cannot be resumed from the app.
- Links: user prompts are not linked; a Markdown link's title is not clickable (its URL is);
  a URL running directly into following non-space text (such as CJK) includes that text and
  may be refused. Live path detection depends on SwiftTerm; use an explicit
  relative prefix (`./`) for bare filenames. File locations reveal in Finder,
  not at a line in an editor.
- New sessions: the folder reservation covers this app only, and only sessions whose cwd
  is exactly that folder. A Freehand that changes folder, or another app, is not covered.
  There is a short window between the re-check and `env -C` where a folder swap is not
  detected. While the new session runs, resuming
  any other session in that folder is blocked, even ones that cannot be the new one.
- Activity: "new output" also counts screen redraws, cursor movement and echoed typing;
  it says nothing about whether a turn is running. Output while the window is in the
  background but the tab is shown is not marked. Marks are not kept after relaunch.
- Question detection is a display hint, not an authoritative request API. It
  can miss clipped, covered or changed banners, grids wider than 512 columns,
  or be imitated by formatted output. It only follows the displayed request.
- Turns are best effort and specific to Freehand 0.1.5 and 0.2.0 lock handling. A turn shorter
  than the 0.5 s interval can be missed; a finish shows up to about 1 s late. Only the direct
  child is checked: a `freehand` wrapper that forks the real CLI as a grandchild shows only
  LIVE. If sampling keeps failing during a turn, RUNNING stays until a later sample or the
  exit. "Finished" includes interrupted turns and failures. Minimized, non-key and
  compact shell-only windows do not count as attended. Unread marks
  are not kept after a tab ends or after relaunch.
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
- Indexing time for the largest real journals has not been measured.

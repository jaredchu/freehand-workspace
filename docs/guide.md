# Freehand Workspace guide

[Run the app](../README.md#run) · [Projects](#projects) · [New sessions](#new-session) ·
[Sidebar status](#sidebar-status) · [Focus Mode](#focus-mode) · [Activity](#activity) · [Embedded terminal](#embedded-terminal)

## Local sessions

Drag an empty part of the sidebar toolbar or a conversation header to move the
window. Double-click that space to zoom the window or restore its previous
size without entering full screen. If macOS is set to minimize or do nothing
on title-bar double-click, Workspace follows that choice. Buttons and selectable
session text keep their usual behavior.

- The sidebar groups sessions by project folder. Different paths to one folder (a
  symbolic link, a trailing slash) are merged into one group. Two projects with the same
  name in different folders stay separate, and the name is followed by the parent folder
  (or the full path) to tell them apart. Each project has a bold name and a
  collapse chevron. Its sessions are indented below it as one-line rows: the title and how
  long ago it was last active (such as `2h` or `3d`), or its terminal status while its
  Freehand runs here.
  Hover a header for its folder, or a session for its full title, session ID and date.
  Click the magnifying glass at the top of the sidebar or press ⌘F to search by
  project, title, session ID or folder (not message text). Press Esc in the search field
  to clear and close it. Use **Refresh** (⌘R) to reload the list.
- **Rename a session** (current source, not v0.1.0): right-click a saved sidebar
  row, choose **Rename…**, edit its title in the field above the list and press
  Return. The field names the session you are renaming. Escape or leaving the
  field cancels. Use a nonempty, single-line name. A new terminal needs a listed
  session before it can be renamed. The edit changes the shared `session.json`
  title, not the journal, session ID or running process. If another edit won,
  refresh and try again. Avoid simultaneous renames in different apps.
- In Freehand itself, type `/rename New title` at the prompt. Use **Refresh**
  (⌘R) if the sidebar or a resumed terminal still shows the previous title.
- Selecting a session shows the newest 30 user and assistant messages. Use **Older** (⌘[),
  **Newer** (⌘]) and **Latest** (⌘L) to page. Rewound turns, tool events, reasoning,
  context-only messages and leading `<context>` blocks are not shown. Long messages
  are shortened to 20,000 characters. A preview is refused, rather than shown with
  possibly wrong turns, if the journal has a line over 16 MB or a rewind after an
  unreadable line that may have been a prompt. If the journal changes while it is read
  or paged, use **Retry** or **Reload**. In the current source, an automatic list
  reload (another Freehand exiting, a new session syncing) keeps the open History
  page and Find. If the saved session briefly drops out of the list during a
  metadata update, Workspace hides the preview and checks again automatically.
  You can switch away at any time. If it doesn’t return, use **Refresh** (⌘R)
  once the session is readable. Refresh also reloads a changed journal.
- **⌘-click** a web link in an assistant message to open it in your browser,
  or a [file location](#links-and-file-locations) to reveal it in Finder. Plain
  clicks don't open links. The **Copy Link** menu copies the original text.
  The preview stays selectable and displays Markdown as written. In
  `[https://label.example](https://target.example)` only the destination is linked.
  URLs with credentials, references over 2,048 UTF-8 bytes or cut off by the
  preview limit stay plain text. Each message links up to 200 destinations and
  lists up to 50 in the menu.
- **Resume Here** checks the session, checks everything again right before starting, and
  then runs Freehand in an embedded terminal in the detail pane. There is no confirmation
  dialog; nothing starts on selection, Refresh or focus, only when you click. It does not
  send a prompt. The History header shows the session ID and folder. While that
  conversation's Freehand runs here, History shows a **History | Live** switch
  instead of Resume Here; choose **Live** to return to the terminal.
- **Resume in Terminal** (the arrow menu next to Resume Here) does the same two checks,
  then opens a new Terminal window that runs `freehand --resume <id>` in that folder. macOS
  may first ask you to allow control of Terminal. It is unavailable while any Freehand runs
  inside the app, so that Quit can always wait for every child.
- If a check fails, nothing starts and the reason appears in a red bar at the top of the
  detail pane (visible even with the sidebar collapsed) until you dismiss it with ✕ or ⇧⌘D.
  ⇧⌘D dismisses only the topmost dismissible bar (a project-list error first, then a launch
  error, then why Freehand ended, then a notice), shown as a hint next to its ✕; the terminal
  keeps keyboard focus.
- A working folder containing a `..` component is refused for both, because it could
  resolve to a different folder.

### Delete a session

In current source (after Build 14), right-click a saved sidebar row and choose
**Delete…**. Check the title and full session ID, then choose **Move to
Trash** or **Cancel**. The action applies to the row you clicked, even if another
conversation is open. The project folder, project settings and Scheduler run
records are not deleted.

Exit embedded Freehand tabs first: `/new` and `/resume` can switch sessions
without telling Workspace. Standalone project shells can stay open. Close this
session in other apps too; an idle CLI doesn’t hold a turn lock. Workspace
refuses a held turn lock, a scheduled job shown as running, or a session
containing its own working or project folder. If the session changed, refresh
with ⌘R and try again.

**Recovery:** This is Freehand’s Trash, not the Mac Trash. Before Freehand
cleanup removes the entry, move the whole `<session-id>` folder from
`$FREEHAND_HOME/trash/` back to `$FREEHAND_HOME/sessions/` and refresh.
`FREEHAND_HOME` defaults to `~/.freehand`. Never merge or replace an existing
folder. Workspace also refuses to overwrite an existing Trash entry. Freehand
0.1.5’s `freehand gc` uses a default age of 30 days for trash cleanup.

### Find in conversation

In History, press **⌥⌘F** or click the text-search icon next to the title.
Type a phrase and press **Return**. The first match is highlighted in yellow
and the counter shows its position. Press Return again or use the down and up
arrows in the find bar to move between matches, wrapping at either end. Press
Escape in the field or click × to close Find and stay on that page.

- Search covers all pages of this conversation, oldest first. It ignores case
  and counts non-overlapping occurrences within each visible prompt or answer.
  The same 20,000-character limit per message applies. Hidden context, rewound
  messages, tool events and reasoning are excluded.
- Changing the query, paging manually or leaving History cancels the current
  search. If the journal changed, use **Reload and Retry** to search a fresh
  copy. No search index is saved to disk.
- **⌘F** still searches the sidebar. Neither shortcut searches live terminal
  output. Find in conversation is available in the current source, not v0.1.0.

### Prompt outline

In History, press **⌘G** or click the turn range in the footer (the numbered
list icon in a narrow window). Click a prompt to jump to it, or type its turn
number and press **Return**. The destination prompt is highlighted. Press
**Escape** to cancel without changing pages. No terminal is started.

The outline shows the first visible line of each numbered user prompt. It
loads previews as you scroll, starting near the current page or the last jump.
Rewound and context-only messages are excluded. Queued follow-ups share a
turn and do not get separate numbers. If the journal changed, choose **Reload
History** and reopen the outline. Available in the current source, not v0.1.0.

### Pin history beside a terminal

In History, scroll to the answer you want and click the pin next to Find. Choose
a running conversation (in the sidebar or [Activity](#activity)) to see the page on
its right. Switching between running conversations keeps that reference at its
reading position. Pinning doesn't start a terminal, send text, select another
conversation or mark one as read.

- Scroll the pinned page independently. Select text and press **⌘C** to copy it.
  Click the terminal to type again. The initial position within a long message
  is approximate because lines wrap differently in the narrower column.
- Pin another page to replace the reference, or click **×** to remove it. In a
  narrow window the page collapses. Widen the window to show it or click **Unpin**.
- Only the current preview page is kept in memory, not a live feed. Hiding its
  project removes it. If the journal has changed or disappeared when checked
  when you switch terminals or Refresh, open History again and pin a fresh page.
- This is separate from pinning a project folder. A history pin doesn't survive
  quitting Workspace. Available in the current source, not v0.1.0.

### Projects

- **Add Project Folder…** (top of the sidebar or the empty sidebar) adds an existing folder chosen in
  a standard Open panel to Freehand's project list, and shows it again if it was hidden (see
  [Freehand's project settings](#freehands-project-settings)). It does not pin it.
- Each project header has a pin button (filled when pinned; also in its context menu) to pin
  or unpin it, including projects found from sessions. Pinned projects are listed first,
  even with no sessions yet.
  Pins are local to this app and independent of Freehand's project list.
- Pins are only folder paths, saved in the app's own preferences (`FreehandWorkspace.Projects`),
  separately for each `FREEHAND_HOME`. Unpinning removes the path from that list only.
  Pinning writes nothing to project folders or to Freehand's files, and conversations are not
  saved.
- A pinned folder that no longer exists stays listed with a warning so you can unpin it.
  Nothing can be started there. The warning appears as soon as the folder is pinned, also
  when you pin a project found from a session whose folder is gone.
- Folders are looked up (links resolved, existence checked) in the background, at **Refresh**
  and when you pin, so a slow or unresponsive volume does not freeze the window. A new pin
  appears once its folder has been checked.
- Search also matches pinned projects by name and folder.

### Freehand's project settings

- At launch and at each **Refresh** the app reads `web_projects` from Freehand's
  `config.json` in `FREEHAND_HOME` (or `~/.freehand`). Reading never writes the file. The app
  ignores every other setting, including the `projects` trust map. The Freehand CLI started
  here gets the same `FREEHAND_HOME` and reads its own settings.
- `web_projects.added` folders that exist and have no session or pin yet are listed after the
  other projects, newest added first, so you can start a session there. They are not pins.
- `web_projects.hidden` folders are not listed, searched, previewed or counted, even when
  pinned (the pin is kept) or when only a session's `project` names them (a worktree; its own
  folder is still used to resume). Terminals that are already open keep running.
- Entries that are not absolute paths are ignored, and a missing file means nothing is added
  or hidden. If the file cannot be read (not JSON, a symbolic link, over 1 MB), the sidebar
  shows a warning and keeps the settings it last read successfully.
- **Hide Project** (a project header's context menu) hides it at once, without a dialog: the
  folder is added to `web_projects.hidden` and removed from `web_projects.added`, together
  with any other path to the same folder (a symbolic link, a trailing slash). A short notice
  at the top of the detail pane says how to show it again; it clears itself after about ten
  seconds or with ✕. No session is deleted, open terminals keep running, and a pin is kept.
  A folder that no longer exists can be hidden too.
- **Add Project Folder…** stores the chosen folder's real path in `web_projects.added` and
  removes it, and any other path to the same folder, from `web_projects.hidden`. To show a
  hidden project again, add its folder. A hidden folder that no longer exists can only be
  shown again by editing `config.json`.
- Both save the file the way Freehand does: they hold Freehand's `config.lock` in
  `FREEHAND_HOME`, read the latest `config.json`, change only those lists, and replace the
  file in one step with a private temporary file. Everything else in the file, unknown
  settings included, stays exactly as it was. `FREEHAND_HOME` and `config.json` are created if
  they are missing. If the file is not valid JSON, has a setting of an unexpected type or a
  repeated key, is a symbolic link, is not a regular file or is over 1 MB, or if Freehand
  holds its lock for about two seconds, nothing is changed and a red bar at the top of the
  detail pane explains why (it never shows the file's contents). It stays until you dismiss it
  with ✕, and no other hide or add can start until then. If the folder path now points
  elsewhere, refresh and try again. After a successful save, hidden folders disappear
  immediately and added folders appear as soon as the automatic refresh finishes.
- While the project list is saving, Workspace prevents Quit and window close, and says so in
  the detail pane. Try again when the save finishes. If it fails, dismiss the error before
  quitting.

### New session

- Each project header has a **New Session** button (+, also in its context menu); an empty
  project also shows it in its row. One click checks the folder,
  `FREEHAND_HOME` and the `freehand` executable, checks them again right before starting, and
  starts Freehand in a live terminal in the detail pane as `/usr/bin/env -C <folder> <freehand>`: no `--resume`, no
  prompt, no `-p`, nothing typed. There is no confirmation dialog. If Freehand asks whether
  to trust the folder or to sign in, answer it in the terminal.
- The folder must be the real folder: a path through a symbolic link, with `..`, or one that
  was replaced between the two checks is refused, with the reason shown in the detail pane.
- A **New session** row appears first under its project. Once Freehand creates
  the session, Workspace checks for its ID and title while the terminal is open.
  The sidebar checks about once a second; there's no need to refresh or exit.
  A trust prompt can delay creation. **History** in the terminal header shows
  the matched conversation while Freehand keeps running. When a shown new
  session exits, Workspace takes a few final looks, reloads the list and then
  shows that conversation's History, subject to the exceptions below. If it
  can't tell which conversation was created, the detail pane says so and you
  choose it in the sidebar; Workspace never guesses the newest one.
  Freehand's own session picker may omit an empty session until its first message.
- Freehand doesn't tell the app which ID it created. For display only, Workspace
  looks for a single new interactive session in the launch folder. If more than
  one appears, it keeps the terminal separate rather than picking the latest.
  The terminal retains its own local identity and the folder stays reserved.
- Until that Freehand exits, its folder is reserved: **New Session** shows the existing terminal,
  and **Resume Here** is unavailable for any session in that folder, since one of them may be
  the new session. The folder is the one it started in: its path as started, any alias of it,
  or the same folder after a rename. The reservation follows the launch folder,
  not a different folder reached by replacing its path with a symbolic link.
  When the terminal exits, its reservation ends at once and the session list refreshes.

**Check the folder and session ID before continuing.** After a folder move,
a saved row grouped under a different project opens history rather than the
original terminal. Use [Activity](#activity) to return to the running terminal. If
metadata is temporarily unreadable, Workspace retries automatically. If the
row is still missing after the file becomes readable, use **Refresh** (⌘R).
While Workspace checks whether a worktree belongs to a hidden project, its
row and live count may briefly be withheld. If metadata is temporarily unreadable,
the cached session title follows the same search rules as a saved session.
Clearing search restores the row. Search does not change the project's live
count or switch terminals.

### Sidebar status

- Check the sidebar row or [Activity](#activity) for a session’s status. The current
  source no longer repeats it in the conversation header:
  - **LIVE** (green): Freehand's process is open and no turn is seen running.
  - **RUNNING** (blue): Freehand is working on a turn.
  - **WAITING** (orange question mark): Freehand paused the turn for your answer.
  - **QUESTION** (teal question mark): Freehand asked for input but can continue
    without it. The question can remain open after the turn finishes.
  - **UNREAD** (purple check): a turn finished while its terminal was not shown (help: *Turn finished ·
    unread*). It clears as soon as you show that terminal. "Finished" includes an interrupted turn;
    it says nothing about success.
  - **STOPPING…** (orange): the process is being stopped. Stopping or exiting never marks a
    turn as finished. In the current source (not v0.2.0) an exited Freehand leaves no
    terminal or entry behind; v0.2.0 kept it as an **ENDED** (grey) tab until closed.
- **Answer a question** (current source, Freehand 0.2.0): choose the session,
  then press **F2** in Live. Select an option or type your answer and press
  **Enter**. **F3** skips the request; **Esc** backs out without dismissing it.
  Showing a terminal does not answer a question. The badge follows the current
  prompt, not the number of questions.
- Workspace checks for Freehand’s question heading and key hint just above the
  input box after terminal output. This is best effort: a hidden or clipped prompt,
  a redraw or a different Freehand layout may hide the badge. Workspace retains
  only the status from this check. Respond in Freehand, not in Workspace menus.
- A terminal counts as shown when its Freehand view is visible in the active, key
  Workspace window. A minimized window or compact shell-only view doesn't count.
  A completed turn stays unread until you bring Freehand back into view, even
  when the question mark takes the place of the unread check.
- RUNNING comes from Freehand's own session lock: during a turn Freehand keeps
  `sessions/<id>/.state/session.lock` open. About twice a second, and only while a Freehand
  runs here, the app lists the open files of its own direct child process (never any other process)
  and looks for that file under its `FREEHAND_HOME`. It never opens, reads or locks the file,
  and this lock check uses no terminal text and keeps no paths. This is best effort: turns shorter than about half
  a second can be missed, a finished turn is reported up to about a second late, and if the
  check fails the status stays as it was. It works the same for resumed and new sessions, also
  after `/new`. The turn indicator does not identify sessions.
- A blue arrow before the title marks the current session, whether you're viewing history
  or a terminal. Background output doesn’t add a second dot to the session or project.
  Hover over a session’s status or open [Activity](#activity) to check for **new output**.
  This can be a redraw; it never makes a conversation RUNNING or UNREAD. Showing
  the terminal clears the output mark. **UNREAD** takes precedence over **new output**.
- New-session rows come before saved history, newest first. If the project is
  no longer listed, [Activity](#activity) still has its terminals. A project
  header, even when collapsed, shows the count of open processes with one
  glyph for the most urgent of them (WAITING, QUESTION, UNREAD, RUNNING, LIVE), whatever the search shows;
  hover for the counts.

### Scheduled sessions

Since v0.4.0, a saved session started by Freehand Scheduler
can show a symbol beside its age. Hover over it for the job ID, start time and,
when available, finish time and duration. These details also appear in the
row’s accessibility label.

- **Running** (calendar with clock): Scheduler last recorded the run as active.
  Workspace does not check whether that process is still alive.
- **Completed** (checkmark seal): Scheduler recorded success. This does not
  independently verify what the job did.
- **Failed** (cross in an octagon) or **Interrupted** (stop circle): Scheduler
  recorded that outcome.

In current source, the **Completed** checkmark is **purple until you read the
result**, then gray. Open its latest History page in the active window. If the
job finished while an older copy was open, refresh (⌘R) or reopen the session.
The tooltip and spoken label also indicate unread results. Earlier builds did
not track this, so even old results start unread. Workspace remembers viewed
results in its preferences per `FREEHAND_HOME`, not in Scheduler or Freehand
files. Scheduled work does not generate alerts or add to the Dock count.

**Review across projects** (current source, after v0.4.0): Open **Activity**
for a single list, even if no terminal is running. Calendar entries open the
latest saved History without starting Freehand. **Working** includes running
jobs, **Unread** includes completed results, and **Needs Attention** lists
unreviewed failures and interruptions. Failure and interruption symbols keep
their colors after review. Hidden projects are excluded; search doesn't narrow
this menu. Without matching Scheduler records there are no extra controls.

- Viewing the current latest page in the active window clears a finished result
  from Activity and Focus, leaving History open. If History is unavailable or
  empty, choose **Mark Scheduled Result as Reviewed** in History or right-click
  the sidebar row for the same action. Until then ⇧⌘U returns to the oldest
  unread result; you can also pick another entry directly in Activity.
- To clear a backlog, choose **Activity → Mark All Scheduled Results as Reviewed…**
  and confirm. This includes failures and interruptions across listed projects,
  even outside the current search. It skips running sessions and hidden projects,
  and doesn't delete History or change jobs.

Workspace checks about every ten seconds. If you resume the session here,
its live terminal status takes priority. The scheduled outcome describes the
original run, not your later work.

This requires an installed Scheduler LaunchAgent using the same Freehand home
and the default run history location. Manual jobs and sessions without a
unique matching record have no Scheduler badge. Workspace reads the agent
configuration and run metadata, not job reports or errors. It never starts
or changes a job. See [supported layouts and limits](../tickets/013-scheduler-status.md#data-and-limits).

### Focus Mode

Click the filter button at the bottom right of the sidebar. Its icon fills in
when Focus Mode is on. **Workspace → Focus Mode** and **⇧⌘F** work even when
the sidebar is collapsed. Available in source after v0.2.0.

- Focus lists sessions that are **LIVE**, **RUNNING**, **WAITING**, **QUESTION** or **UNREAD** here,
  including a new session before Workspace finds its saved conversation. Rows
  for [scheduled sessions](#scheduled-sessions) also appear while running or
  awaiting review in current source. **STOPPING…**, other saved History, project
  shells, and projects left empty (or with only a pin) are left out. Rows appear
  and disappear as Freehand starts or exits.
- Every matching row is listed in its usual order, without **Show more**. Search
  (⌘F) still works the same way and only narrows the focused list. Hidden
  projects stay hidden.
- The footer shows how many rows are listed, for example `3 active · 120 sessions`.
  When nothing matches, **Show All Projects** turns Focus Mode off. During
  a search, **Search All Projects** turns it off and keeps the search text.
- Focus Mode changes only the sidebar. It never changes what the detail pane
  shows, a draft, pinned History, an older History page or a running process.
  An unsaved rename stays open when its row leaves the list or Focus Mode is
  toggled.
  After Ctrl+D in the last active conversation, you can still use **Resume Here**
  in its saved History even though the row has disappeared. Turning Focus Mode
  off restores the normal paginated sidebar.
- The setting is remembered across launches in Workspace's own preferences. It
  is off by default and never written to Freehand's `config.json`.

### Activity

In the current source (not v0.2.0), one **Activity** menu at the top of the window
replaces v0.2.0's terminal tab strip and the sidebar footer's terminal menu. It is
available with the sidebar collapsed and disappears when there is no activity
or scheduled result awaiting review. Its label summarizes, for example `3 live · 1 running · 1 unread · 1 shell`;
in a narrow window it shortens to status symbols with counts, then to an icon.

- **Questions** comes first when present, with paused sessions first. If a turn
  finishes unseen with a question still open, its single entry appears under
  **Unread** as **QUESTION · unread** until viewed, then returns to **Questions**.
  It counts toward both totals. A question alone never triggers a turn alert.
- Next are **Needs Attention** when applicable, then **Unread** conversations
  (oldest first), **Working**,
  **Idle** and **Stopping** ones, then **Project terminals**. Each entry shows the
  project, title and status, never a folder path. Identical titles get the end of
  the session ID (longer if those ends match), or a number for a new session without
  one. **· shown** marks only what is on screen now: in a narrow window showing just
  the shell, Freehand is not marked. Project shells are
  listed separately and never counted as live conversations. A **Stopping**
  shell stays listed but cannot be selected. Exited processes disappear by
  themselves; there is nothing to close.
- **Jump to Oldest Unread** (⇧⌘U) is at the top while anything is unread.
  Opening the menu marks nothing read; choosing a live entry shows it and gives it the
  keyboard, also from the sidebar search field, without clearing the search or
  starting anything. If a shell begins shutting down while the menu is open,
  choosing it leaves the current conversation and keyboard focus alone.
  If search has focus and a hidden shell you choose exits before it appears,
  the keyboard stays in search. Entries that have already exited do nothing.
  Since v0.4.0, a menu item from an ended run also does nothing if
  you’ve already resumed that same conversation. Reopen Activity to choose
  its new run. **Workspace → Activity** offers the same entries.
- It also reaches live conversations whose project is hidden or filtered out, without
  showing the hidden row or its path.

### Unread alerts

In the current source (not v0.1.0), the Dock badge counts running conversations
with unread turns, not messages, questions or terminal output. Viewing one clears its mark.
The badge goes away when none are unread; an exit also removes the mark.

- Choose **Workspace → Jump to Oldest Unread** (⇧⌘U), or the same item at the
  top of [Activity](#activity), to visit the oldest unread live turn or completed
  scheduled result. Scheduled entries use the finish time (start time if absent);
  live turns use the time Workspace marked them unread. Repeat after reading to
  visit the next one. Failures and interruptions are separate under **Needs Attention**. This works even when sidebar search hides
  the row, without clearing your search. The command is disabled when nothing is
  unread or switching is temporarily held.
- **Workspace → Notify When Turns Finish** is off by default. In the bundled
  macOS app, turn it on to request notification permission. A local alert says
  **Turn finished** and can show the project name and conversation title, including on
  the lock screen if your macOS settings allow it. No conversation body or
  terminal output is sent. A finished turn may have been interrupted.
- The preference applies across projects and Freehand homes. Turn it off in
  the same menu. If permission is denied, check **System Settings → Notifications**
  and try again. The Dock count and shortcut work independently, including in
  `swift run`, where the notification toggle is unavailable.

### Reopen previous sessions

After quitting with conversations running from **Resume Here**, look for **Reopen previous**
at the bottom of the sidebar on the next launch. Choose one session to resume it
in a new terminal. The menu shows project, current title and session ID so you
can tell similar conversations apart. Opening the app or the menu starts nothing.
Each choice goes through the normal Resume Here checks. Click × next to the menu
to forget the offer without deleting sessions or closing any terminal.

- On accepted quit, Workspace saves the session IDs, working folders and folder
  identities in its own preferences, separately for each `FREEHAND_HOME`. It does
  not save prompts, terminal output, titles, drafts or processes. Canceling quit
  leaves the previous list alone. Quitting without eligible conversations clears it.
- **New Session** terminals are not included, even if Workspace has found a matching
  conversation. Neither are external Terminal.app windows or stopping
  terminals. Hidden, missing, moved or ambiguous sessions are skipped on relaunch.
- This is in the current source, not v0.1.0. A version with this feature must
  have saved the list before the next launch can offer it.

### Links and file locations

In the current source, only **⌘-click** opens a link in the embedded terminal,
History or pinned History. Earlier builds also opened web links on plain clicks.

- `http://` and `https://` links open in your browser.
- Local files and folders are selected in Finder, not opened or executed.
  For example, `Sources/App.swift:42:7` reveals `Sources/App.swift`. A line
  or column suffix does not open an editor. A missing path beeps instead.
- Relative references use the working folder of the session that printed them.
  A pinned page keeps its own folder when you switch terminals. Absolute paths,
  `~/` paths and local `file:///` URLs are also supported. In History, enclose
  paths containing spaces in backticks or double quotes. Live detection depends
  on SwiftTerm. Use `./` for unusual filenames or dotted symbols. History avoids
  linking ambiguous code, commands, host:port text and partial bracketed paths.

### Drop files into chat

In the current source (after v0.5.0), drag files or folders from Finder onto
**Live** in a running Freehand conversation. Workspace pastes one quoted
absolute path per item at the cursor, in order. It may look up a Finder file
reference, but doesn't read the contents, move files, change the clipboard or
press Return. If Finder stays active, click the terminal before typing. You can
edit the paths or add instructions before sending. The paths themselves are part of the
message, and Freehand can use its tools to read files later.

- **Images:** Freehand 0.2.0 recognizes PNG, JPEG, GIF and WebP paths and can
  read and attach the images. Check the draft for `[Image #1]` and any warnings.
  Freehand can also recognize image paths when you submit a message.
- Use the normal chat prompt. Like Paste, a drop goes to Freehand’s current
  input, which may instead be an answer field, search or a `!` command. It
  doesn't target History, Project Terminal or a background conversation.
- Drop up to 32 local file URLs at once. Workspace rejects the whole drop if
  an item isn't a local file URL or can't be inserted safely. Examples include
  line breaks, conflicting quotes, Freehand placeholder text and ambiguous image
  names like `photo.png.txt`. Finish composing marked text first. The terminal
  must have bracketed paste enabled. Freehand applies its own attachment limits.

### Paste an image

Press **⌃⇧⌘4** and drag to copy a screenshot, then focus the embedded Freehand
prompt and press **⌘V**. Look for `[Image #1]` in the draft before pressing
Return. Pasting the image does not submit it.

- Workspace checks clipboard formats only on Paste. For PNG or TIFF without
  plain text or a file URL, it sends Freehand's **⌃V** shortcut. Freehand reads
  the clipboard, converts TIFF and checks its image size limit (4,000,000 bytes
  by default in 0.1.5). Workspace doesn't store a copy of the attachment.
- If a source supplies both text and an image, **⌘V** pastes text. Use **⌃V**
  for the image. Copying a file in Finder isn't the same as copying its pixels.
- Automatic image paste is in the current source. With older builds or in
  Terminal.app, use **⌃V** at the Freehand 0.1.5 prompt.

### Project Terminal

In a running conversation, press **Ctrl + `~`** (the backtick/tilde key; Shift
is optional in either terminal). You can also click the **Project Terminal** icon
next to **Stop…** or choose **Workspace → Toggle Project Terminal**. This starts
your macOS account's login shell in the conversation's original working folder,
not another Freehand session. The current shortcut replaces **⌥⌘T** in v0.2.0.

- **Focus:** Explicitly opening the terminal focuses the shell. Returning to a
  conversation or jumping to unread targets Freehand, even if a shell is open.
  Click the pane you want
  before typing or pasting. The shell uses normal terminal input, not Freehand's
  image or Shift+Return shortcuts. The blue sidebar arrow still marks Freehand.
- **Layout:** Drag the divider or double-click to reset it. If the detail area
  is narrower than 747 points, switch between the shell and **Freehand** instead
  of showing both. If a page is pinned, **History** shows it again; click
  the terminal icon in the Freehand header to go back to the shell.
- **Hide:** Click **×** or press **Ctrl + `~`** again. Your commands keep running.
  [Activity](#activity) lists every live shell under **Project terminals**;
  choose one to show it and give it the keyboard, even a hidden one. Switching
  conversations does not start a shell or change its directory. Each running
  Freehand has its own shell, even for the same project. **Start:** shows its
  original location, not changes from `cd`. Workspace omits that path for
  hidden projects and standalone shells. An existing shell in a hidden project
  remains reachable, but you cannot start or restart one there. Terminal output
  itself can still include paths.
- **End:** Use `exit` at the shell prompt or choose **… → End Terminal…** to
  stop it after confirmation. You can read the output, restart or dismiss the
  ended terminal while its Freehand runs. **Stop…** on the left affects only Freehand.
- **After Freehand exits** (current source, not v0.2.0): a running shell keeps
  running on its own. It stays in Activity, marked *Freehand exited*, and opens
  alone in the detail pane with **End Terminal…**. If you were working in the shell
  (it had the keyboard, or a narrow window showed only it), it stays in front with
  your draft instead of History. If you choose a shell in Activity and Freehand
  exits before the shell appears, the same shell opens on its own and takes
  the keyboard. Hiding it or choosing something else cancels that request.
  Resuming the same conversation never reattaches the old shell. Once the
  shell ends it disappears. Quit includes hidden and lone shells.
  Workspace tries to stop the current foreground job on its own terminal before
  ending the shell. Detached or background jobs may outlive it. Reopening a
  session later does not restart its shell or jobs.
- The shell runs normal login startup files. Workspace doesn't send a command
  or fall back to Home if the starting folder fails validation. Local path links
  use the original working folder, even if you subsequently change directories.

### Embedded terminal

- In current source, Freehand, Project Terminal, History and pinned History
  use **FiraCode Nerd Font Mono** at 14 pt by default. If it isn't installed,
  Workspace uses Menlo, then the system monospace font at the same size.
  To use the preferred font, install it with Font Book and reopen Workspace.
  The app doesn't install fonts or read Kitty settings.
- Press **⌘+** (or **⌘=**) to enlarge conversation text, **⌘−** to shrink it
  and **⌘0** to reset to 14 pt. Workspace remembers the size (10–28 pt) for
  both terminals and History, including pinned pages. Sidebar and header text
  stay the same size. Resizing text clears terminal selections, not drafts.
- Both terminals start with a steady beam cursor and mute the terminal bell.
  Project Terminal keeps up to 5,000 lines of scrollback. Freehand manages
  conversation scrolling itself.
- History and Live show selectable session information on one line beside the
  controls. Hover over it for the full text when space is tight. Project names
  and conversation titles remain in the sidebar.
  Saved History is read-only. Its top-right buttons find text and pin the page.
  **Resume Here** is available when the session isn't running.
- The embedded terminal uses [Adwaita Dark](https://github.com/ewal/kitty-adwaita/blob/main/adwaita_dark.conf)
  by Emil Löfquist ([MIT](kitty-adwaita-LICENSE.txt)). Kitty isn't required. SwiftTerm adjusts
  low-contrast text for readability; Freehand can still supply its own colors.
- At the Freehand prompt, **Shift+Return** or **Option+Return** inserts a new
  line without sending the draft. **Return** sends it. Shift also works with
  keypad Enter. The Shift shortcut is in the current source, not v0.1.0.
  With Apple’s Vietnamese input methods (including Telex), **Shift+Return**
  keeps the word you’re composing and starts a new line. This fix is in
  current source, not v0.4.0.
- In **Live**, Freehand shows “↓ N newer lines” when you scroll up. Press
  **Page Down** (**Fn + ↓**) to move one page toward newer output or
  **End** (**Fn + →**) to return to the bottom and follow new output.
- SwiftTerm handles other keys, mouse, selection, copy, text paste and resizing.
  See [Paste an image](#paste-an-image) for the image shortcut.
  The Live header shows the session ID, folder and `FREEHAND_HOME`.
  Paths are omitted for hidden projects. **History | Live** shows the saved
  conversation while Freehand keeps running.
- **⌘-click** a detected [link or file location](#links-and-file-locations) in the
  terminal. **⌥-click** copies its destination without opening it. With Freehand's
  mouse capture enabled, drag to select and release to copy just the selected
  text, even when the selection ends on a link. Hover over the session ID line
  in the live terminal header for a shortcut reminder.
- Several sessions can run at once, one terminal per session ID (plus new sessions).
  Choosing a running conversation in the sidebar or [Activity](#activity) shows its
  terminal and gives it keyboard focus. Choosing another session, or **History** in the
  header, shows a history. Other terminals keep running, keep their output and anything
  typed, and are never restarted by switching. A running conversation stays reachable
  in Activity even if Search or **Refresh** hides its session from the sidebar.
  (v0.2.0 used a tab strip at the bottom of the detail pane instead.)
- Press **Ctrl+D** in Freehand to exit it cleanly. **Stop…** asks first, for that
  conversation only, then sends SIGTERM, which can interrupt a turn; SIGKILL follows if
  that child is still running after 5 seconds. A child exiting in the background changes
  nothing you are looking at.
- While a resume or new session is being checked or opened in Terminal (a small spinner
  shows next to Resume Here), the sidebar, Activity, **Refresh** and the launch actions are
  disabled; only one is prepared at a time, so repeated clicks start nothing more. Switching
  is also held while **Stop…** is being confirmed and while a quit is waiting.
- Stopping a process or quitting with active terminals asks for confirmation. The
  dialogs name a resumed session by its ID and a new one by project and title (with
  the same distinction as Activity), never by folder. Errors and notices appear inline at the top of the detail pane and never take
  keyboard focus from the terminal.
- The window cannot be closed while Freehand or a project shell runs here. ⌘Q asks once, only
  if something would be stopped, listing every running session (and new session), whether to
  keep running or stop them all, then waits for every one to exit before quitting; nothing new
  starts meanwhile. ⌘Q also cancels a resume or new session that is still being checked, even
  if you then choose Keep Running. While a Terminal window is being opened, the window cannot
  be closed and quitting waits. If opening Terminal fails, the app does not quit; it shows the
  error.
- When Freehand exits (current source, not v0.2.0), its terminal and output are
  released at once and the session list reloads. If it was on screen, the detail
  pane shows that conversation's latest History with **Resume Here** ready; nothing
  starts until you click it. If the list did not show that conversation at that moment
  (for example while Freehand rewrote its metadata), Workspace waits for the reload
  after the exit before letting you choose. A new session returns only to a conversation identified
  for certain (see [New session](#new-session)). If it exited unexpectedly or failed
  to start, a red bar says why (for example exit code 125 when the folder could not
  be entered) until you dismiss it or resume; **Resume Here** works meanwhile. Ctrl+D,
  **Stop…** and Quit show no error. Saved History holds the conversation, not the
  terminal's full scrollback. v0.2.0 instead kept an ENDED tab until **Back to History**
  or ✕ closed it.

Resume is refused if a Freehand turn is running in the session. This check is best
effort. It cannot see a Freehand window that is open but idle on the same session,
so look for one before you resume. Demo mode never launches anything.

See [project context](context.md) for the file format assumptions, costs and
[limitations](context.md#limitations).

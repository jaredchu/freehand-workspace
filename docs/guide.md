# Freehand Workspace guide

[Run the app](../README.md#run) · [Projects](#projects) · [New sessions](#new-session) ·
[Sidebar status](#sidebar-status) · [Embedded terminal](#embedded-terminal)

## Local sessions

- The sidebar groups sessions by project folder. Different paths to one folder (a
  symbolic link, a trailing slash) are merged into one group. Two projects with the same
  name in different folders stay separate, and the name is followed by the parent folder
  (or the full path) to tell them apart. Each project has a bold name and a
  collapse chevron. Its sessions are indented below it as one-line rows: the title and how
  long ago it was last active (such as `2h` or `3d`), or its terminal status if it has a tab.
  Hover a header for its folder, or a session for its full title, session ID and date.
  Click the magnifying glass at the top of the sidebar or press ⌘F to search by
  project, title, session ID or folder (not message text). Press Esc in the search field
  to clear and close it. Use **Refresh** (⌘R) to reload the list.
- **Rename a session** (current source, not v0.1.0): right-click a saved sidebar
  row, choose **Rename…**, edit its title and press Return. Escape or leaving the
  field cancels. Use a nonempty, single-line name. A new terminal needs a listed
  session before it can be renamed. The edit changes the shared `session.json`
  title, not the journal, session ID or running process. If another edit won,
  refresh and try again. Avoid simultaneous renames in different apps.
- In Freehand itself, type `/rename New title` at the prompt. Use **Refresh**
  (⌘R) if the sidebar or a resumed tab still shows the previous title.
- Selecting a session shows the newest 30 user and assistant messages. Use **Older** (⌘[),
  **Newer** (⌘]) and **Latest** (⌘L) to page. Rewound turns, tool events, reasoning,
  context-only messages and leading `<context>` blocks are not shown. Long messages
  are shortened to 20,000 characters. A preview is refused, rather than shown with
  possibly wrong turns, if the journal has a line over 16 MB or a rewind after an
  unreadable line that may have been a prompt. If the journal changes while it is read
  or paged, use **Retry** or **Reload**.
- **⌘-click** a web link in an assistant message to open it in your browser,
  or a [file location](#links-and-file-locations) to reveal it in Finder. Plain
  clicks don't open links. The **Copy Link** menu copies the original text.
  The preview stays selectable and displays Markdown as written. In
  `[https://label.example](https://target.example)` only the destination is linked.
  URLs with credentials, references over 2,048 UTF-8 bytes or cut off by the
  preview limit stay plain text. Each message links up to 200 destinations and
  lists up to 50 in the menu.
- **Resume Here** checks the session, checks everything again right before starting, and
  then runs Freehand in a new terminal tab in the detail pane. There is no confirmation
  dialog; nothing starts on selection, Refresh or focus, only when you click. It does not
  send a prompt. The full session ID and folder are shown under the title. A session that
  already has a tab shows **Show Terminal** instead.
- **Resume in Terminal** (the arrow menu next to Resume Here) does the same two checks,
  then opens a new Terminal window that runs `freehand --resume <id>` in that folder. macOS
  may first ask you to allow control of Terminal. It is unavailable while any Freehand runs
  inside the app, so that Quit can always wait for every child.
- If a check fails, nothing starts and the reason appears in a red bar at the top of the
  detail pane (visible even with the sidebar collapsed) until you dismiss it with ✕ or ⇧⌘D.
  ⇧⌘D dismisses only the topmost dismissible bar (a project-list error first, then a launch
  error, then a notice), shown as a hint next to its ✕; the terminal keeps keyboard focus.
- A working folder containing a `..` component is refused for both, because it could
  resolve to a different folder.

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
an open terminal tab to see the page on its right. Switching terminal tabs keeps
that reference at its reading position. Pinning doesn't start a terminal, send
text, select another conversation or mark a tab as read.

- Scroll the pinned page independently. Select text and press **⌘C** to copy it.
  Click the terminal to type again. The initial position within a long message
  is approximate because lines wrap differently in the narrower column.
- Pin another page to replace the reference, or click **×** to remove it. In a
  narrow window the page collapses. Widen the window to show it or click **Unpin**.
- Only the current preview page is kept in memory, not a live feed. Hiding its
  project removes it. If the journal has changed or disappeared when checked
  on a tab switch or Refresh, open History again and pin a fresh page.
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
  starts Freehand in a new tab as `/usr/bin/env -C <folder> <freehand>`: no `--resume`, no
  prompt, no `-p`, nothing typed. There is no confirmation dialog. If Freehand asks whether
  to trust the folder or to sign in, answer it in the terminal.
- The folder must be the real folder: a path through a symbolic link, with `..`, or one that
  was replaced between the two checks is refused, with the reason shown in the detail pane.
- A **New session** row appears first under its project. Once Freehand creates
  the session, Workspace checks for its ID and title while the terminal is open.
  The sidebar checks about once a second; there's no need to refresh or exit.
  A trust prompt can delay creation. **Back to History** normally returns
  to the matched conversation, subject to the exceptions below.
  Freehand's own session picker may omit an empty session until its first message.
- Freehand doesn't tell the app which ID it created. For display only, Workspace
  looks for a single new interactive session in the launch folder. If more than
  one appears, it keeps the terminal separate rather than picking the latest.
  The tab retains its own local identity and the folder stays reserved.
- Until that Freehand exits, its folder is reserved: **New Session** shows the existing tab,
  and **Resume Here** is unavailable for any session in that folder, since one of them may be
  the new session. The folder is the one it started in: its path as started, any alias of it,
  or the same folder after a rename. The reservation follows the launch folder,
  not a different folder reached by replacing its path with a symbolic link.
  When the terminal exits, its reservation ends and the session list refreshes.

**Check the folder and session ID before continuing.** After a folder move,
a saved row grouped under a different project opens history rather than the
original terminal. Use the tab strip to return to the running terminal. If
metadata is temporarily unreadable, Workspace retries automatically. If the
row is still missing after the file becomes readable, use **Refresh** (⌘R).
While Workspace checks whether a worktree belongs to a hidden project, its
row and live count may briefly be withheld. If metadata is temporarily unreadable,
the cached session title follows the same search rules as a saved session.
Clearing search restores the row. Search does not change the project's live
count or switch terminals.

### Sidebar status

- Every terminal tab has one status, shown the same way in its sidebar row, the tab strip, the
  terminal header and the footer menu:
  - **LIVE** (green): Freehand's process is open and no turn is seen running.
  - **RUNNING** (blue): Freehand is working on a turn.
  - **UNREAD** (purple check): a turn finished while the tab was not shown (help: *Turn finished ·
    unread*). It clears as soon as you show the tab. "Finished" includes an interrupted turn;
    it says nothing about success.
  - **STOPPING…** (orange) and **ENDED** (grey): the process is being stopped or has ended.
    Stopping or exiting never marks a turn as finished.
- A tab counts as shown when its Freehand view is visible in the active, key
  Workspace window. A minimized window or compact shell-only view doesn't count.
  A completed turn stays **UNREAD** until you bring Freehand back into view.
- RUNNING comes from Freehand's own session lock: during a turn Freehand keeps
  `sessions/<id>/.state/session.lock` open. About twice a second, and only while a tab's Freehand
  runs, the app lists the open files of its own direct child process (never any other process)
  and looks for that file under the tab's `FREEHAND_HOME`. It never opens, reads or locks the file,
  reads no terminal text and keeps no paths. This is best effort: turns shorter than about half
  a second can be missed, a finished turn is reported up to about a second late, and if the
  check fails the status stays as it was. It works the same for resumed and new sessions, also
  after `/new`. The turn indicator does not identify sessions.
- A blue arrow before the title marks the current session, whether you're viewing history
  or a terminal. A blue dot marks new output in a background tab (not repeated next to
  **UNREAD**). New output is separate from turns: it can
  be a redraw, and it never makes a tab RUNNING or UNREAD. Output that arrived before you last
  showed a tab never marks it afterwards, even if you switch away again quickly.
- New-session rows come before saved history, newest first. If the project is
  no longer listed, the tab strip and footer still have its terminals. A project
  header, even when collapsed, shows the count of open processes with one
  glyph for the most urgent of them (UNREAD, then RUNNING, then LIVE), whatever the search shows;
  hover for the counts.
- The sidebar footer lists every terminal tab with its status for a quick return, even when the
  search hides it, with a short summary such as `2 open · 1 running · 1 unread`.

### Unread alerts

In the current source (not v0.1.0), the Dock badge counts tabs marked **UNREAD**,
not messages or terminal output. Viewing a tab clears its mark. The badge goes
away when no tabs are unread.

- Choose **Workspace → Jump to Oldest Unread** (⇧⌘U) to focus the tab that has
  been unread the longest. Repeat to visit the next one. This works even when
  sidebar search hides the row, without clearing your search. The command is
  disabled when there are no unread tabs or tab switching is temporarily held.
- **Workspace → Notify When Turns Finish** is off by default. In the bundled
  macOS app, turn it on to request notification permission. A local alert says
  **Turn finished** and can show the project name and tab title, including on
  the lock screen if your macOS settings allow it. No conversation body or
  terminal output is sent. A finished turn may have been interrupted.
- The preference applies across projects and Freehand homes. Turn it off in
  the same menu. If permission is denied, check **System Settings → Notifications**
  and try again. The Dock count and shortcut work independently, including in
  `swift run`, where the notification toggle is unavailable.

### Reopen previous sessions

After quitting with running **Resume Here** tabs, look for **Reopen previous**
at the bottom of the sidebar on the next launch. Choose one session to resume it
in a new terminal. The menu shows project, current title and session ID so you
can tell similar conversations apart. Opening the app or the menu starts nothing.
Each choice goes through the normal Resume Here checks. Click × next to the menu
to forget the offer without deleting sessions or closing any terminal.

- On accepted quit, Workspace saves the session IDs, working folders and folder
  identities in its own preferences, separately for each `FREEHAND_HOME`. It does
  not save prompts, terminal output, titles, drafts or processes. Canceling quit
  leaves the previous list alone. Quitting without eligible tabs clears it.
- **New Session** tabs are not included, even if Workspace has found a matching
  conversation. Neither are external Terminal.app windows, stopping or ended
  tabs. Hidden, missing, moved or ambiguous sessions are skipped on relaunch.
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

In a working Freehand tab, click **Terminal** or choose **Workspace → Toggle
Project Terminal** (**⌥⌘T**). This starts your macOS account's login shell in
that tab's original working folder, not another Freehand session. It's available
in current source, not v0.1.0.

- **Focus:** Explicitly opening the terminal focuses the shell. Returning to a
  conversation or jumping to unread targets Freehand, even if a shell is open.
  Click the pane you want
  before typing or pasting. The shell uses normal terminal input, not Freehand's
  image or Shift+Return shortcuts. The blue sidebar arrow still marks Freehand.
- **Layout:** Drag the divider or double-click to reset it. If the detail area
  is narrower than 747 points, switch between the shell and **Freehand** instead
  of showing both. If a page is pinned, **History** shows it again; click
  **Terminal** in the Freehand header to go back to the shell.
- **Hide:** Click **×** or press **⌥⌘T** again. Your commands keep running. A
  terminal symbol on the tab marks a live shell. Switching tabs does not start
  a shell or change its directory. Each tab has its own shell, even for the
  same project. **Start:** shows its original location, not changes from `cd`.
- **End:** Use `exit` at the shell prompt or choose **… → End Terminal…** to
  stop it after confirmation. You can read the output, restart or dismiss the
  ended terminal. **Stop…** on the left affects only Freehand. If Freehand ends
  first, closing its tab asks before stopping a running shell. Quit includes
  hidden shells. Workspace tries to stop the current foreground job on its own
  terminal before ending the shell. Detached or background jobs may outlive it.
  Reopening a session later does not restart its shell or jobs.
- The shell runs normal login startup files. Workspace doesn't send a command
  or fall back to Home if the starting folder fails validation. Local path links
  use the original working folder, even if you subsequently change directories.

### Embedded terminal

- The embedded terminal uses [Adwaita Dark](https://github.com/ewal/kitty-adwaita/blob/main/adwaita_dark.conf)
  by Emil Löfquist ([MIT](kitty-adwaita-LICENSE.txt)). Kitty isn't required. SwiftTerm adjusts
  low-contrast text for readability; Freehand can still supply its own colors.
- At the Freehand prompt, **Shift+Return** or **Option+Return** inserts a new
  line without sending the draft. **Return** sends it. Shift also works with
  keypad Enter. The Shift shortcut is in the current source, not v0.1.0.
- SwiftTerm handles other keys, mouse, selection, copy, text paste and resizing.
  See [Paste an image](#paste-an-image) for the image shortcut.
  The header shows the project, title, full session ID, folder,
  `FREEHAND_HOME` and the tab's status (**LIVE**, **RUNNING**, **STOPPING…** or **ENDED**).
- **⌘-click** a detected [link or file location](#links-and-file-locations) in the
  terminal. **⌥-click** copies its destination without opening it. With Freehand's
  mouse capture enabled, drag to select and release to copy just the selected
  text, even when the selection ends on a link. Hover over the link icon in the
  terminal header for a reminder.
- Several sessions can run at once, one terminal per session ID (plus new sessions). While any terminal exists,
  a tab strip at the bottom of the detail pane lists **History** and one tab per session with its
  project, title and status (see [Sidebar status](#sidebar-status)). Matching project names and
  titles show a short session ID. Hover for the full ID and folder. Choosing a tab, or a
  sidebar session that has one, shows that terminal and gives it keyboard focus. Choosing
  another session or **History** shows a history. Terminals in other tabs keep running,
  keep their output and anything typed, and are never restarted by switching. A tab stays
  reachable even if Search or **Refresh** hides its session from the sidebar.
- Press **Ctrl+D** in Freehand to exit it cleanly. **Stop…** asks first, for that tab
  only, then sends SIGTERM, which can interrupt a turn; SIGKILL follows if that child is
  still running after 5 seconds. A child exiting in another tab changes only its own tab.
- While a resume or new session is being checked or opened in Terminal (a small spinner
  shows next to Resume Here), the sidebar, tabs, **Refresh** and the launch actions are
  disabled; only one is prepared at a time, so repeated clicks start nothing more. Switching
  is also held while **Stop…** is being confirmed and while a quit is waiting.
- Stopping a process or quitting with active terminals asks for confirmation. Errors and notices appear inline at the top of the detail pane and never take
  keyboard focus from the terminal.
- The window cannot be closed while Freehand or a project shell runs here. ⌘Q asks once, only
  if something would be stopped, listing every running session (and new session), whether to
  keep running or stop them all, then waits for every one to exit before quitting; nothing new
  starts meanwhile. ⌘Q also cancels a resume or new session that is still being checked, even
  if you then choose Keep Running. While a Terminal window is being opened, the window cannot
  be closed and quitting waits. If opening Terminal fails, the app does not quit; it shows the
  error.
- When Freehand exits or fails to start, its tab shows why (for example exit code 125
  when the folder could not be entered) and keeps the output. **Back to History** closes it
  and reloads the session list and the conversation; the tab's ✕ button only closes it.
  Only then can that session be resumed here again.

Resume is refused if a Freehand turn is running in the session. This check is best
effort. It cannot see a Freehand window that is open but idle on the same session,
so look for one before you resume. Demo mode never launches anything.

See [project context](context.md) for the file format assumptions, costs and
[limitations](context.md#limitations).

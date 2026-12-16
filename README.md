# Freehand Workspace

A macOS prototype for browsing long [Freehand](https://github.com/microsoft/FreeHand)
conversations before returning to the original terminal. This is an independent
experiment. By default it reads your local Freehand sessions without changing them.
It can run `freehand --resume` in a terminal inside its window, or open it in Terminal,
or start a new Freehand session in a project folder, but only when you ask. It changes
Freehand's project list in `config.json` only when you hide a project or add a project folder.

## Run

On macOS 14 or later with a Swift 6.2+ toolchain (needed by the
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.99.6 dependency; the package
itself still uses Swift 5 language mode) and the macOS SDK, run from this folder:

```sh
swift run freehand-workspace          # local Freehand sessions
swift run freehand-workspace --demo   # generated sample sessions only
swift test                            # synthetic fixtures and a synthetic `freehand` script only
```

The first build fetches SwiftTerm. Browsing requires no accounts or API keys. To resume,
install the Freehand CLI. Quit with ⌘Q.

Local mode reads `$FREEHAND_HOME/sessions`, or `~/.freehand/sessions` when
`FREEHAND_HOME` is unset. `FREEHAND_HOME` must be an absolute path.

## Local sessions

- The sidebar groups sessions by project folder. Different paths to one folder (a
  symbolic link, a trailing slash) are merged into one group. Two projects with the same
  name in different folders stay separate, and the name is followed by the parent folder
  (or the full path) to tell them apart. Search matches project, title, session ID and
  folder, but not message text. Use **Refresh** (⌘R) to reload the list.
- Selecting a session shows the newest 30 user and assistant messages. Use **Older** (⌘[),
  **Newer** (⌘]) and **Latest** (⌘L) to page. Rewound turns, tool events, reasoning,
  context-only messages and leading `<context>` blocks are not shown. Long messages
  are shortened to 20,000 characters. A preview is refused, rather than shown with
  possibly wrong turns, if the journal has a line over 16 MB or a rewind after an
  unreadable line that may have been a prompt. If the journal changes while it is read
  or paged, use **Retry** or **Reload**.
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

### Projects

- **Add Project Folder…** (toolbar, and the empty sidebar) adds an existing folder chosen in
  a standard Open panel to Freehand's project list, and shows it again if it was hidden (see
  [Freehand's project settings](#freehands-project-settings)). It does not pin it.
- Each project header has a pin button (and a context menu) to pin or unpin it, including
  projects found from sessions. Pinned projects are listed first, even with no sessions yet.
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

- Each project header has a **New Session** button (speech bubble with +, also in its context
  menu); an empty project also shows it in its row. One click checks the folder,
  `FREEHAND_HOME` and the `freehand` executable, checks them again right before starting, and
  starts Freehand in a new tab as `/usr/bin/env -C <folder> <freehand>`: no `--resume`, no
  prompt, no `-p`, nothing typed. There is no confirmation dialog. If Freehand asks whether
  to trust the folder or to sign in, answer it in the terminal.
- The folder must be the real folder: a path through a symbolic link, with `..`, or one that
  was replaced between the two checks is refused, with the reason shown in the detail pane.
- Freehand assigns the new session's ID; the app does not guess it. The tab is labelled
  **New session** with a local tab number that is never shown or used as a session ID. It
  keeps that tab while it runs and after it ends.
- Until that Freehand exits, its folder is reserved: **New Session** shows the existing tab,
  and **Resume Here** is unavailable for any session in that folder, since one of them may be
  the new session. The folder is the one it started in: its path as started, any alias of it,
  or the same folder after a rename. If that path is later replaced by a link to another
  folder, the other folder is not reserved and does not show the tab; sessions recorded at
  the original path stay reserved. The sidebar and the launch actions use the same rule.
  Tabs that were already open stay usable, and other folders are not affected. When it exits,
  the session list refreshes so the new session can be found and resumed.

### Sidebar status

- A session with a terminal tab shows **LIVE**, **STOPPING…** or **ENDED** in its row, an eye
  when its tab is shown, and a blue dot when it printed output while its tab was not shown.
  New sessions get their own **New session** row under the project of the folder they started
  in (if no listed project is that folder any more, the tab strip and footer still have it). A project
  header shows a green count of open Freehand processes in that folder, whatever the search shows.
- The sidebar footer lists every terminal tab (open count and new output) for a quick
  return, even when the search hides it.
- **LIVE** means Freehand's process is open. Neither it nor new output means Freehand is
  working on a turn: output can be a redraw, and a quiet terminal can be busy.
- Output that arrived before you last showed a tab never marks it afterwards, even if you
  switch away again quickly.

### Embedded terminal

- The embedded terminal uses [Adwaita Dark](https://github.com/ewal/kitty-adwaita/blob/main/adwaita_dark.conf)
  by Emil Löfquist ([MIT](docs/kitty-adwaita-LICENSE.txt)). Kitty isn't required. SwiftTerm adjusts
  low-contrast text for readability; Freehand can still supply its own colors.
- Type directly in it. Keyboard, mouse, selection, copy and paste (⌘C, ⌘V) and resizing
  are handled by SwiftTerm. The header shows the project, title, full session ID, folder,
  `FREEHAND_HOME` and whether Freehand is **LIVE**, **STOPPING…** or **ENDED**.
- Several sessions can run at once, one terminal per session ID (plus new sessions). While any terminal exists,
  a tab strip above the detail pane lists **History** and one tab per session with its
  project, title and **LIVE**, **STOPPING…** or **ENDED**. Matching project names and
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
- Only two things ask for confirmation: **Stop…** and quitting while Freehand is running
  here. Errors and notices appear inline at the top of the detail pane and never take
  keyboard focus from the terminal.
- The window cannot be closed while any Freehand here runs or is starting. ⌘Q asks once, only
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

## Try the demo

1. Search for `Trace` in the sidebar. Two projects have the same conversation title.
2. Choose Harbor’s 10,000-turn conversation. The newest 20 turns appear first.
3. Use **Older** (⌘[) to find the thumbnail recommendation at turn 9,980.
   Use **Newer** (⌘]) or **Latest** (⌘L) to return.
4. Switch to Orchard. Its conversation should open on its own latest page.

See [project context](docs/context.md) for the file format assumptions, costs and
limitations.

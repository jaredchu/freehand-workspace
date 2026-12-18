# Freehand Workspace v0.3.0 — Focus, Flow & Terminal Comfort

**Source-only prerelease for macOS.** Download `Freehand-Workspace-0.3.0-source.zip`
and `SHA256SUMS` from the release assets. To verify the ZIP, run
`shasum -a 256 -c SHA256SUMS` in the folder containing both files.

## What’s new since v0.2.0

**Pick up where you left off.** Exit a resumed Freehand session with Ctrl+D
and Workspace returns to History if the saved conversation is still visible.
Click **Resume Here** to continue. There’s no ended tab to close. History
keeps saved messages, not terminal scrollback. If you’re working in a
project shell when Freehand exits, the shell stays open.

**Switch conversations without managing tabs.** Open **Activity** in the
toolbar to see unread conversations first, then other live sessions and
project shells. Use **History | Live** to read saved messages without
stopping a running session.

**Focus on active work.** Press **⇧⌘F** or click the filter at the bottom
right of the sidebar. Focus Mode shows only projects with LIVE, RUNNING or
UNREAD conversations and only those conversations. Search still works
within that list. Toggle it off to see saved sessions again.

**Make the terminal easier to read.** Freehand, Project Terminal and History
(including pinned pages) share one text size. The default is 14 pt FiraCode
Nerd Font Mono when installed, with Menlo and system monospace fallbacks.
Both terminals start with a steady beam cursor and a silent bell. Project
Terminal now keeps 5,000 lines of scrollback. Freehand’s own scrolling is
unchanged.

| Shortcut | Action |
| --- | --- |
| **Ctrl + `~`** (Shift optional) | Show or hide Project Terminal from a live terminal |
| **⌘+** or **⌘=** | Increase conversation text size |
| **⌘−** | Decrease conversation text size |
| **⌘0** | Reset to 14 pt |

Workspace remembers your size (10–28 pt) without resizing navigation or
headers. The compact header keeps session details and actions on one line.
Double-click empty space in the top bar to zoom the window. Workspace
also respects the macOS settings to minimize or do nothing.

## Build and try it

Source only; no prebuilt Mac app. The deployment target is macOS 14.
Building requires Swift 6.2 or newer and the macOS SDK. Local sessions
target Freehand CLI 0.1.5. From the source folder, try the generated demo
without a Freehand account or local history:

```sh
swift run freehand-workspace --demo
```

Quit the demo, then run `swift run freehand-workspace` for local sessions.
The demo is for browsing; Activity and Focus Mode are local-session features.

## Activity and History fixes

- Activity lists stopping shells but disables selection. If Freehand exits
  while a shell you chose is opening, that shell still opens on its own.
- When another session exits during a metadata update, Workspace can recover
  an open History page, scroll position and Find query if the saved session
  briefly disappears and returns.

## Before using local sessions

Check the folder and session ID before resuming. Workspace may not detect an
idle session in another window. Project Terminal runs your login shell’s
startup files. Finish important jobs before ending a terminal or quitting.

Full keyboard-only navigation and VoiceOver testing remain pending.

[User guide](https://github.com/jaredchu/freehand-workspace/blob/v0.3.0/docs/guide.md) · [MIT license](https://github.com/jaredchu/freehand-workspace/blob/v0.3.0/LICENSE) · [Report an issue](https://github.com/jaredchu/freehand-workspace/issues)

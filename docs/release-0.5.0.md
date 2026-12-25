# Freehand Workspace v0.5.0 — Review scheduled work and manage sessions

**Source-only prerelease for macOS.** From the [v0.5.0 release page](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.5.0),
download `Freehand-Workspace-0.5.0-source.zip`
and `SHA256SUMS` into the same folder. From that folder, run
`shasum -a 256 -c SHA256SUMS` and check for `OK` before extracting the ZIP.
In the extracted folder, run `swift run freehand-workspace --demo`.

Build with Swift 6.2 or later
and the macOS SDK. The first build fetches the pinned SwiftPM dependencies.
The [demo](../README.md#run) needs no Freehand installation or account.
No prebuilt app is included.

## Review scheduled results across projects

Open **Activity** even when no terminal is running. Scheduled sessions appear
in **Focus** while running or awaiting review. A purple checkmark means a
completed result is unread.
Select its calendar entry to open saved History without starting Freehand.
Viewing the latest page in the active window marks the result reviewed.

If History is empty or unavailable, choose **Mark Scheduled Result as Reviewed**.
The bulk action in Activity includes failures and interruptions outside the
current search, but skips hidden projects and running jobs. Review status is
stored in Workspace preferences. It does not change jobs or verify their work.
See [Scheduled sessions](guide.md#scheduled-sessions) for supported setups.

## Move a saved session to Freehand Trash

Exit embedded Freehand tabs and close the session in other apps first.
Right-click the saved row, choose **Delete…**, and check the full session ID
before confirming. Workspace moves the session, not the project folder, to
Freehand’s Trash. It refuses to overwrite an existing Trash entry.

This is not the Mac Trash. Freehand cleanup can remove trashed sessions.
See [recovery instructions](guide.md#delete-a-session) before restoring one.

## Embedded terminal

- With Apple’s Vietnamese input methods, **Shift+Return** commits the marked
  word and inserts a newline at the Freehand prompt.
- New and resumed embedded Freehand sessions append `~/.local/bin` to `PATH`
  if absent, keeping existing entries first. This does not edit shell profiles
  or change Project Terminal.

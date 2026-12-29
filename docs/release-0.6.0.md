# Freehand Workspace v0.6.0 — Question badges and Finder drops

**Source-only prerelease for macOS.** No prebuilt app is included. Build with
Swift 6.2 or later and the macOS SDK. The deployment target is macOS 14.

## See which sessions need an answer

With Freehand 0.2.0, look for a question mark in the sidebar or Focus Mode,
or check the status in **Activity**. **WAITING** means the turn is paused for
you. **QUESTION** means Freehand can keep working, and the question may stay
open after the turn ends.

Select the session and press **F2** in **Live** to open the question. Then
answer it or press **F3** to skip. Viewing the terminal clears its unread
mark, not the question. A question alone
doesn’t trigger a turn alert. Workspace recognizes the prompt on screen, so it
can miss a clipped or hidden banner. [About question badges](guide.md#sidebar-status)

## Drop files into a chat

Drag up to 32 local files or folders from Finder onto **Live**. Workspace pastes
quoted paths without pressing Return. Use the normal chat prompt: a drop goes
to the current input, which could instead be a search, answer or `!` command.

Freehand 0.2.0 can read and attach images instead of leaving their paths as
text. Check the draft for full paths, image placeholders and warnings before
sending. [Supported drops and limits](guide.md#drop-files-into-chat)

## Build and try the demo

Download `Freehand-Workspace-0.6.0-source.zip` and `SHA256SUMS` from the
[v0.6.0 release page](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.6.0)
into the same folder. In that folder run `shasum -a 256 -c SHA256SUMS`.
Check for `OK` before extracting the ZIP.

Inside the extracted folder, run `swift run freehand-workspace --demo`.
The first build fetches the pinned dependencies. The [demo](../README.md#try-the-demo)
uses fictional history and needs no account. To try the new features, quit the
demo and [start a live Freehand session](../README.md#browse-and-resume-local-sessions).

# Freehand Workspace

Find an earlier answer in your [Freehand CLI](https://github.com/microsoft/FreeHand)
history and resume the right session on macOS. Freehand Workspace groups
conversations by project folder, lets you page through long chats, and runs
multiple Freehand terminals in tabs.

![Freehand Workspace on macOS showing Harbor’s photo grid conversation, an unread Orchard session and a running Atlas terminal](docs/images/freehand-workspace-macos.png)

*Mock data in the native app. The projects, conversations and terminal activity
are fictional. The blue arrow marks the session on screen.*

**Status:** Independent SwiftUI prototype. [v0.1.0](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.1.0)
is a source-only prerelease. Build it on your Mac using the instructions below.

[Release notes and checks](docs/first-release.md) · [User guide](docs/guide.md) ·
[Report an issue](https://github.com/jaredchu/freehand-workspace/issues)

## Run

You need macOS 14 or later, the macOS SDK, and Swift 6.2 or newer. The first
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

The demo uses generated sessions. It never reads your history or starts Freehand.
Quit with **⌘Q** before switching to local mode.

## Browse and resume local sessions

```sh
swift run freehand-workspace
```

Workspace reads `~/.freehand/sessions` or `$FREEHAND_HOME/sessions` if you set
`FREEHAND_HOME` to an absolute path. **⌘F** matches project names, titles,
session IDs and folders, not message text. Select a conversation to preview it.

- **Resume Here** starts the Freehand CLI in an embedded terminal. Use the arrow
  menu for Terminal.app. Check the displayed folder and session ID first: an
  idle session in another window may not be detected.
- **New Session** starts Freehand in the project folder. The new row appears
  first and follows the session title when Workspace finds a single match.
  See [how Workspace matches sessions](docs/guide.md#new-session).
- **RUNNING** means a turn is in progress. **UNREAD** means a turn ended while
  you were away, not that it succeeded. See [terminal status](docs/guide.md#sidebar-status).

Browsing doesn't change session files. Starting or resuming a session requires
[Freehand](https://github.com/microsoft/FreeHand); the current integration targets
0.1.5. **Hide Project** and **Add Project Folder** change Freehand’s shared
project list. [Project settings and undo](docs/guide.md#freehands-project-settings)

## Support and development

Maintained by [@jaredchu](https://github.com/jaredchu), independently of Microsoft.
[Open an issue](https://github.com/jaredchu/freehand-workspace/issues) with your
macOS, Swift and Freehand versions, steps to reproduce and expected behavior.
Use mock data rather than posting session files, private prompts or credentials.

Run `swift test` for the automated suite. See the [user guide](docs/guide.md)
for controls and the [project context](docs/context.md) for design decisions,
verification and [limitations](docs/context.md#limitations).

## License and credits

Freehand Workspace is licensed under the [MIT License](LICENSE).
Third-party licenses apply to their respective components: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm/blob/2ac12e98beadedc67cd56e622285a38f369075b8/LICENSE)
and Emil Löfquist’s [Adwaita Dark color scheme](docs/kitty-adwaita-LICENSE.txt).

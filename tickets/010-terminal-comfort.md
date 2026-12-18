# FW-010 · Terminal comfort and typography

**Status:** Released in the [v0.3.0 source prerelease](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.3.0).
A visual check of Nerd Font icons is still pending.

## Font default

Use **FiraCode Nerd Font Mono Regular at 14 pt** for Freehand, Project Terminal,
History and pinned History. This replaces the initial 16 pt terminal-only default.
[ConversationTypography](../Sources/FreehandWorkspace/Workspace.swift) resolves
one font for SwiftTerm and SwiftUI, falling back to Menlo Regular and then the
system monospace font at the same size.
No font is bundled or installed and no Kitty files are read.

All 185 Swift tests passed (139 Workspace, 46 Core). An isolated AppKit check
found `Menlo-Regular` at 14 pt in both terminal views and verified that the
SwiftUI History font matched.
After the Mono family correction, a native check resolved `FiraCodeNFM-Reg`
at 14 pt in both terminals and verified the shared SwiftUI History font.

## Interface typography

- Use the system face for navigation. Pane titles are 14 pt semibold, sidebar
  projects use headline and sessions use body. Metadata and counts use callout;
  status badges use semibold subheadline. Counts use fixed-width digits.
- Default to the 14 pt conversation face for messages and terminals. Use the same
  face at callout size for paths and session IDs.
- History and Live use one row with the session ID first, then paths where
  allowed. Keep the text selectable and show it in full on hover. The header
  uses icon buttons for Find, Pin and Project Terminal, while
  Resume and Stop retain labels. Session status stays in the sidebar and Activity.
  Link shortcuts are in the live session ID tooltip, not a separate icon.
- Checked synthetic History and Live windows at 760 and 1040 pt, including a
  narrow switch to History with the terminal running. All 185 tests passed.
- In source after Build 8, the single 44 pt History and Live bar replaces the
  two-row breadcrumb and metadata layout. The 16 pt horizontal insets remain.
  The sidebar reserves space for Activity even when idle.
- Native checks at 760 and 1040 pt verified the four sidebar buttons kept
  their positions across History, Resume Here, Live and the switch back to
  History. All 192 Swift tests passed (146 Workspace, 46 Core).

## Terminal controls

- Both embedded terminals start with a steady beam and suppress the terminal
  bell. Programs can still select their own cursor style.
- The owner narrowed the 5,000-line scrollback change to Project Terminal.
  Freehand handles its own conversation scrolling, so its SwiftTerm buffer
  keeps the default. No change to terminal lifetimes or exit handling.
- The owner dropped idle pointer hiding. No mouse timer or custom hiding.
- ⌘+ (also ⌘=) and ⌘− adjust the shared size from 10 to 28 pt
  in 1 pt steps. ⌘0 resets it to 14 pt. Workspace remembers the size across
  launches and applies it to running and new terminals, saved and pinned
  History and demo messages, without scaling headers or sidebar text.

### Verification

An isolated native check used synthetic History and a simulated Freehand
process alongside a real project shell. Sending 5,500 lines to each view
left 500 scrollback rows in Freehand and 5,000 in the shell. Both reported
a steady beam and a silent bell. ⌘+ and ⌘= each enlarged the text; the
shared History row reflowed. ⌘− and ⌘0 also worked. The same processes and
draft survived zoom and resizing between 760 and 1040 pt. Stop and Quit still
asked for confirmation. A second launch restored 15 pt.

All 202 Swift tests passed (156 Workspace, 46 Core). See the
[preference and view tests](../Tests/FreehandWorkspaceTests/TerminalComfortTests.swift)
and [two-PTY integration test](../Tests/FreehandWorkspaceTests/EmbeddedTerminalTests.swift).

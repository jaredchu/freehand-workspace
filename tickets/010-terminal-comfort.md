# FW-010 · Terminal comfort and typography

**Status:** Font default implemented in source, not released. Other preferences
pending. **Next:** verify the preferred font on a Mac with it installed, then
add the terminal controls below.

## Font default

Use **FiraCode Nerd Font Regular at 14 pt** for Freehand, Project Terminal,
History and pinned History. This replaces the initial 16 pt terminal-only default.
[ConversationTypography](../Sources/FreehandWorkspace/Workspace.swift) resolves
one font for SwiftTerm and SwiftUI, falling back to Menlo Regular and then the
system monospace font at the same size.
No font is bundled or installed and no Kitty files are read.

All 185 Swift tests passed (139 Workspace, 46 Core). An isolated AppKit check
found `Menlo-Regular` at 14 pt in both terminal views and verified that the
SwiftUI History font matched.
The installed-font path and icon rendering still need a visual check.

## Interface typography

- Use the system face for navigation. Pane titles are 14 pt semibold, sidebar
  projects use headline and sessions use body. Metadata and counts use callout;
  status badges use semibold subheadline. Counts use fixed-width digits.
- Keep the 14 pt conversation face for messages and terminals. Use the same
  face at callout size for paths and session IDs.
- Keep headings on one line. When space is tight, hide the project name before
  truncating the session title. The full name remains in help and accessibility
  text. The header uses icon buttons for Find, Pin and Project Terminal, while
  Resume and Stop retain labels. Session status stays in the sidebar and Activity.
  Link shortcuts are in the live session ID tooltip, not a separate icon.
- Checked synthetic History and Live windows at 760 and 1040 pt, including a
  narrow switch to History with the terminal running. All 185 tests passed.

## Remaining acceptance checks

- Use a steady beam cursor and silence the terminal bell in both terminals.
- Allow 5,000 lines of live scrollback; do not retain ended terminals.
- Hide the pointer after three idle seconds over the terminal only. Restore it
  on movement, leaving the pane or switching away.
- Let ⌘+, ⌘− and ⌘0 adjust and reset terminal text size. Persist the size
  across launches and keep History, shortcuts and terminal input independent.
- Preserve Stop and Quit confirmations. Check narrow panes, resizing and
  simultaneous live sessions with isolated fixtures.

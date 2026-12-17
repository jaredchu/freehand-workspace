# FW-005 · Pin history beside a terminal

**Status:** Released in [v0.2.0](README.md#released-in-v020) (source only) · Original target: v0.5.0

I want to consult an earlier answer while typing in a different conversation.
Pin one read-only history pane beside the [active terminal](../docs/guide.md#embedded-terminal),
not a second terminal or a persistent project pin.

## Acceptance criteria

- [x] Pin a page in session A, switch to terminal B, then terminal C. The same
  reference stays visible at its reading position; no additional process starts.
- [x] The reference supports scrolling and copying. Typing in the active terminal
  goes only to that terminal. Pinning and closing never send text or lose a draft.
- [x] Only the active conversation has the blue selection arrow. The reference
  does not clear unread state for another tab.
- [x] At the minimum window width, collapse the reference or offer an explicit
  way to hide it without covering the terminal. Closing it restores normal layout.
- [x] Hiding the referenced project removes the pane. If its history becomes
  stale or unavailable, do not display content from a substitute session.

## Outcome and verification

[Pin history](../docs/guide.md#pin-history-beside-a-terminal) is a read-only,
in-memory page. [PinnedHistory](../Sources/FreehandWorkspace/PinnedHistory.swift)
uses the first visible message and its fractional offset for the initial position.

- All 156 Swift tests passed, including [page and identity checks](../Tests/FreehandWorkspaceTests/HistoryFindTests.swift)
  for pending reads, journal replacement, missing or ambiguous sessions and hidden projects.
- Native check: pinned turn 42 in A, selected B, scrolled and switched to C.
  The pane retained its scroll offset. A drag selection copied the expected text
  to a private pasteboard. Only B and C ran, with the correct selection and focus,
  and each received its own draft exactly. A background unread mark survived
  resizing and unpinning. At 760 points the pane collapsed; unpinning restored
  terminal width. Hiding A removed the pin.
- Native Find and prompt outline regression checks passed.

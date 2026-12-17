# FW-003 · Prompt outline

**Status:** Released in [v0.2.0](README.md#released-in-v020) (source only) · Original target: v0.3.0

When I remember the topic or turn number but not an exact phrase, let me browse
my prompts instead of paging through every answer.

## Acceptance criteria

- [x] Clicking the turn range in History or pressing ⌘G opens a popover with a
  turn-number field and a numbered list of first-line prompt previews.
- [x] The list follows visible turn numbering after rewinds, excludes hidden
  context and loads previews on demand rather than decoding every prompt on open.
- [x] In a 500-turn history with rewinds, choosing prompt 120 or entering 120
  shows the same prompt on the correct page without changing the selected session.
- [x] Invalid numbers, cancellation and changed journals never jump to a different
  turn. Escape returns to the previous view without starting Freehand.

## Outcome and verification

[Prompt outline](../Sources/FreehandWorkspace/PromptOutline.swift) uses the
visible turn index and the same [page reader](../Sources/FreehandWorkspace/HistoryFind.swift)
as Find. See the [guide](../docs/guide.md#prompt-outline).

- All 147 Swift tests passed, including [journal numbering](../Tests/FreehandCoreTests/JournalTests.swift)
  and [navigation tests](../Tests/FreehandWorkspaceTests/HistoryFindTests.swift)
  for invalid input, rewinds, stale journals, canceled jumps and Find state.
- In a native 500-turn fixture with a rewind, entering 120 and clicking row 120
  both reached prompt 120 on the same page. Invalid input and Escape left the
  page intact. No terminal started. Native Find checks passed again.
- With 10,000 synthetic turns already indexed, a local debug run took about
  87 ms from ⌘G to the first observed preview and loaded just 11 rows on open.
  This is a sample, not a latency guarantee. Using a lazy stack avoided the
  table delegate warning seen with the initial List implementation.

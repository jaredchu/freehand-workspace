# FW-002 · Find in conversation

**Status:** Released in [v0.2.0](README.md#released-in-v020) (source only) · Original target: v0.3.0

I remember a phrase from an earlier answer, not its page. Add an inline find bar
for the selected history. Keep ⌘F for [sidebar search](../docs/guide.md#local-sessions).

## Acceptance criteria

- [x] ⌥⌘F opens Find in History. Enter starts a search across all pages of this
  conversation. Show match count, highlight the current hit and provide previous
  and next controls that load the corresponding page.
- [x] Search only user and assistant text eligible for display. Exclude rewound
  messages, hidden context, reasoning and tool events. Do not persist an index.
- [x] In a synthetic 1,000-turn journal with a unique phrase at turn 420 and a
  rewound duplicate, report one match and jump directly to turn 420.
- [x] A new query or session switch cancels stale results. If the journal changes,
  offer a retry rather than jumping using outdated offsets. Scanning must not
  block navigation or terminal input.

## Outcome and verification

See [Find in conversation](../docs/guide.md#find-in-conversation) for controls
and the preview limit. The [page mapping](../Sources/FreehandWorkspace/HistoryFind.swift)
is reusable for [FW-003](003-prompt-outline.md).

- All 143 Swift tests passed. [Journal tests](../Tests/FreehandCoreTests/JournalTests.swift)
  found a unique phrase at turn 420 in 1,000 turns, ignoring the rewound duplicate
  and hidden context. Coverage includes repeated matches, Unicode and cancellation.
- [History tests](../Tests/FreehandWorkspaceTests/HistoryFindTests.swift) cover
  both directions, wrapping, partial pages, link retention, stale results and retry.
- In a native synthetic session, ⌥⌘F and Return highlighted two matches 300 lines
  apart in turn 420, a prompt at turn 970 and then the first match again. The
  on-screen highlight was checked at each step. Escape closed Find; ⌘F still
  opened sidebar search.

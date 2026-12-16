# Freehand Workspace context

## Goal

Find an earlier answer in a long conversation and continue in the correct
project using Freehand's own terminal. Keep model, tool and session management
in Freehand. A desktop workspace with multiple terminals is a possible direction,
not a requirement for the first test.

## Current experiment

[Workspace.swift](../Sources/FreehandWorkspace/Workspace.swift) is a SwiftUI
mock-up with four synthetic sessions and pages of at most 20 turns. It generates
each displayed reply by number, not by reading or indexing a transcript. The
terminal-styled pane is read-only. SwiftUI is a prototype choice, not a commitment
to a final stack. Run the [navigation exercise](../README.md#try-it) first.

## Next decision

Is project navigation useful even if [web replay improves](https://github.com/microsoft/FreeHand/pull/484)?
Compare finding an older answer against Freehand's `/resume` and web interfaces.
If the workflow helps, test a separate handoff to `freehand --resume <id>`
in the correct working directory using disposable fixtures before live sessions.
Verify the exact session and directory, and avoid launching a second writer on
a busy session. No handoff, real session access or embedded terminal exists yet.

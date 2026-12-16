# Freehand Workspace

A macOS prototype for browsing long [Freehand](https://github.com/microsoft/FreeHand)
conversations before returning to the original terminal. This is an independent
experiment. It uses generated examples only and does not read or launch Freehand.

## Run

On macOS 14 or later with Swift 5.9+ and the macOS SDK, run from this folder:

```sh
swift run freehand-workspace
```

No packages, accounts, or API keys are needed. Quit with ⌘Q.

## Try it

1. Search for `Trace` in the sidebar. Two projects have the same conversation title.
2. Choose Harbor’s 10,000-turn conversation. The newest 20 turns appear first.
3. Use **Older** (⌘[) to find the thumbnail recommendation at turn 9,980.
   Use **Newer** (⌘]) or **Latest** (⌘L) to return.
4. Switch to Orchard. Its conversation should open on its own latest page.

Search matches project and conversation names, not message text. This prototype
measures neither disk loading nor Freehand resume latency. See [project context](docs/context.md)
for the next experiment.

# FW-012 · Jump to latest

**Status:** Closed without shipping, December 18, 2026. No further work planned.

The owner chose Freehand’s existing “↓ N newer lines” hint and native
[Page Down and End shortcuts](../docs/guide.md#embedded-terminal) instead of
another button. No change to Freehand itself was needed.

The prototype recognized the rendered prompt and sent End on click. Isolated
tests verified ordinary jumps and two delayed-redraw repairs, but review
identified ambiguous input ordering during consecutive Page Downs, fractional
trackpad movements and rapid search exit. A screen snapshot cannot reliably
confirm which inputs the CLI has handled. The prototype never shipped.

Removed the overlay, prompt detection, output and input hooks and their
prototype-only tests. The embedded terminal matches its pre-prototype source
hash, including the single-row header. No follow-up review of the discarded
design is required.

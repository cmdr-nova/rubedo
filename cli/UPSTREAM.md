# Terminal UI provenance

The original TypeScript/Ink terminal client's rendering, transcript layout,
input, Markdown, live Python-code views, and Ink patch were adapted from
[Niri](https://tangled.org/okami.mom/niri) at the client boundary. That work
carried forward the existing visual design.

## Go port

The terminal client was later ported to native Go using the Charm libraries
Bubble Tea, Lip Gloss, and Bubbles. The port aimed to preserve transcript
layout, keybindings, slash-command popovers, diff rendering, and virtual
scrolling. These describe the historical port's intent, rather than a continuing
parity certification against the old client.

Commit `646f2611e538efc7ad103f135e78219a9c87bdca` removed the TypeScript/Ink
reference and its visual parity harness. Go is now the only terminal client.
Albedo also has a [web client](../robot-docs/web.md).

For current behavior and contribution rules, use the
[terminal client guide](../robot-docs/tui.md) and
[screen contribution guide](../robot-docs/tui-contributing.md). The current
[history owner](internal/tui/bounded_history.go) limits retained entries and
estimated bytes, with limits stretched while reading older history. Those limits
do not establish a bound on total process memory.
[Event subscriptions](internal/tui/chat_subscription.go) own streamed session
updates. Verify current behavior in these owners rather than treating the port's
historical goals as present-day guarantees.

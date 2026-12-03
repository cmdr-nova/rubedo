# Add or change a terminal screen

Use this guide when changing the [terminal client](tui.md). Preserve its shared
layout and interaction rules instead of designing each list screen
independently.

## Compose the shared components

Build list screens from
[`terminalui.Page`](../cli/internal/terminalui/layout.go),
[`listView`](../cli/internal/tui/list_view.go),
[`chrome.Confirm`](../cli/internal/tui/chrome/confirm.go), and `Match` and
`Words` from [`pickersearch`](../cli/internal/pickersearch/search.go). Embed
[`pageStatus`](../cli/internal/tui/page.go) for loading, saving, errors, and
request generations.

Return the page from the screen's `Page` method and register it with
`terminalclient.BindPage` in `Workspace.mount`. The client renders the active
page at the current terminal size.

Let the frame own clipping, pane placement, and height calculations. Supply the
list, pane, summary, and footer. Do not add screen-specific terminal clipping or
`Height-N` layout constants. Put essential facts first in the pane because short
terminals clip the bottom of the pane. Put errors and notices in the footer, not
in data rows.

Keep list filtering live. Route movement and typing through `listView.update`,
and compute its command before returning the updated model. Use `setRows` to
preserve the cursor's row across reloads. Do not use bare letters as list
actions. Chat and the agents canvas have different input needs and do not use
the list layout.

Keep matcher behavior consistent with the
[web matcher](../web/src/lib/format.ts) and the
[shared search cases](../apps/albedo/test/fixtures/search/cases.json). Change
both clients when changing matching rules.

## Keep requests within their screen generation

Carry the starting generation on every asynchronous request and reply. Use
`pageStatus.settle` or an equivalent generation check before accepting a reply.
Commands can outlive a closed screen, so reopening the screen must use a new
generation. Also invalidate in-flight requests when their target changes.

Keep the last valid rows after a failed refresh. A reply without a listing does
not establish that the listing is empty. Re-read state after a mutation,
including a refused mutation. Follow
[`WebhooksPageModel`](../cli/internal/tui/webhooks_page.go) for the load, save,
and refresh flow.

## Preserve key meanings

Follow these conventions for new list actions:

- Show screen-specific actions in the footer with the primary action first,
  movement next, secondary actions after that, and Escape last.
- Use lowercase for navigation labels and menu headings, while keeping proper
  names, key names, and user content in their original casing.
- Prefer a short verb for an action or a noun for a destination. Use `back` for
  navigation, `cancel` for an edit or confirmation, `close` for a panel, `quit`
  for leaving the client, and `hide` when work continues.

The compact footer keeps labels and drops secondary actions as the terminal
narrows. F1 reads the same hint definitions to display the active screen's
shortcut list, and the footer records clickable cell spans for the hints it
displays. When defining hints in `chrome`, follow these rules:

- Set `Hint.AliasFor` to the primary binding when two shortcuts run the same
  action.
- Keep the input binding in `Hint.Key` and any custom caption in `Hint.Label`.
- Use the paired binding constants in `chrome` for labels such as ↑↓.

Use the row targets recorded when the page was drawn to handle list clicks. In
chat, use `ChatModel.chatLayout` for transcript, editor, and suggestion row
bounds. Include notices and wrapped input when sizing the viewport.

| Key                                          | Action                                                       |
| -------------------------------------------- | ------------------------------------------------------------ |
| Up, Down, Ctrl+P, Ctrl+N, Page Up, Page Down | Move through rows with `listView`.                           |
| Enter                                        | Run the row's main action.                                   |
| Shift+Enter or Alt+Enter                     | Apply the action to this session where session scope exists. |
| Ctrl+X                                       | Drop this session's choice and follow the global choice.     |
| Ctrl+D                                       | Delete, remove, or unlink after confirmation.                |
| Ctrl+E                                       | Edit.                                                        |
| Ctrl+O                                       | Add, create, or link.                                        |
| Ctrl+R                                       | Refresh or retry a load.                                     |
| Escape                                       | Go back, or cancel the current form or confirmation.         |

Do not clear the filter on Escape instead of going back. Keep ordinary typing,
including spaces, available to the filter. Existing exceptions include Ctrl+R
for rename in the [session picker](../cli/internal/tui/session_viewer.go) and
[login profile picker](../cli/internal/tui/login.go). The
[agents canvas](../cli/internal/tui/agents/operations.go) uses Ctrl+X to delete
and Ctrl+F to search. The
[Discord channel view](../cli/internal/tui/discord_page.go) uses Space to cycle
delivery. Preserve existing exceptions when changing those screens rather than
applying the table blindly.

## Confirm consequential actions

Use `confirm` for destructive or far-reaching actions, including replacing a
secret or enabling an option that reloads a session. Let Enter accept and let
Escape or Ctrl+C cancel, while ignoring all other keys. Do not introduce a bare
`y` confirmation or cancel on any other key. Cheap, reversible toggles can act
directly.

Name the affected scope in the confirmation prompt. Because some terminals send
plain Enter for Shift+Enter, the prompt must show whether a choice is global or
session-only before acceptance. If an action cannot succeed, explain the reason
instead of asking a question that can only fail.

## Check the screen

Register relevant states in the
[shot gallery](../cli/internal/testutil/tuishots/gallery.go) and inspect the
rendered result at wide and narrow sizes. Cover filtering, loading, empty
results, errors, forms, and confirmations where applicable. Because ordinary
test runs skip rendering the gallery, set `ALBEDO_SHOT_DIR` and run
`go -C cli test ./internal/tui/... -run TestShotGallery -count=1` for all screen
packages. Follow the
[repository UI review instructions](../AGENTS.md#inspect-ui-changes) for
commands and cleanup.

When keys change, update the affected key-routing tests, real-daemon scenarios
in [`cli/test/e2e`](../cli/test/e2e), and gallery states that show the footer.
Keep focused tests for stale replies and in-flight rendering when those
behaviors change.

## Related pages

- [All topics](README.md)
- [Change Albedo](contributing.md)
- [Terminal client](tui.md)
- [Web client](web.md)

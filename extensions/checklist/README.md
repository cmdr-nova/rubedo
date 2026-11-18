# albedo_ext_checklist

`albedo_ext_checklist` keeps a per-session checklist and reminds the model about
unfinished items before its turn stops.

- [`extension`](src/albedo_ext_checklist.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/checklist.py) exposes
  `checklist.add`, `items`, and `check` through the `checklist` host route.
- [`extension.gleam`](src/albedo_ext_checklist/extension.gleam) contributes
  `/checklist` and the `remind` stop hook.
- [`ledger`](src/albedo_ext_checklist/ledger.gleam) owns checklist rows. The
  extension registers deletion cleanup and a transfer adapter.

See [the extensions reference](../../robot-docs/extensions.md).

[Write an extension](../../docs/extensions.md) uses this component as its worked
example.

ACP reads the retained checklist through the
[session plan snapshot](../../robot-docs/acp.md#session-snapshots). Successful
checklist writes invalidate that snapshot on the calling session's stream.

The ledger keeps the last 50 completed items by first completion. Checking an
item again leaves its completion order intact. Older rows with no recorded
completion order precede newly completed items and retain their creation order.

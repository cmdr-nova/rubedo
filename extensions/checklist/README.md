# Checklist (`albedo_ext_checklist`)

`"checklist"` ([`extension.gleam`](src/albedo_ext_checklist/extension.gleam),
off by default) keeps a per-session checklist that outlives compaction and
reminds the model once about unfinished items when it finishes what the person
asked, not while a background job or cell will still wake it.
[Write an extension](../../docs/extensions.md) uses this package as its worked
example.

- **Requires**: `[]`
- **Uses**: `capability.Inbox`, `capability.SessionState`
- **Tables**: `checklist_items`
- **Plugins**: `AcpPlanPlugin`, `ToolPlugin` (`checklist`), `CommandPlugin`
  (`/checklist`), `HookPlugin` (`remind`), `MigrationPlugin`, `CleanPlugin`,
  `TransferPlugin`, `StatsPlugin`
  ([`checklist.checked`](../../robot-docs/stats.md#extension-facts))

[`checklist.py`](../../python/bindings/session/albedo_plugins/checklist.py)
exposes `checklist.add`, `items`, and `check` over the `checklist` host route.
[`ledger.gleam`](src/albedo_ext_checklist/ledger.gleam) caps item text at 500
Unicode scalars and keeps the latest 50 completed items by first completion.
Re-checking preserves completion order, and legacy rows without completion order
precede newly completed items in creation order. Successful writes invalidate
the session's [ACP plan snapshot](../../robot-docs/acp.md#session-snapshots).

See [extensions](../../robot-docs/extensions.md).

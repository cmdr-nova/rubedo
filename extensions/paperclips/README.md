# albedo_ext_paperclips

`albedo_ext_paperclips` records model reports about friction and lets users
review and answer them.

- [`extension`](src/albedo_ext_paperclips.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/paperclips.py) exposes
  `vent`, `vents`, and `resolve_vent`.
- [`extension.gleam`](src/albedo_ext_paperclips/extension.gleam) contributes
  `/paperclips` and its client operation.
  [`service`](src/albedo_ext_paperclips/service.gleam) handles listing, replies,
  status changes, and deletion.
- [`ledger`](src/albedo_ext_paperclips/ledger.gleam) stores reports, and the
  extension declares their schema migrations and transfer adapter.

See [the paperclips reference](../../robot-docs/paperclips.md).

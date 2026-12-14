# albedo_oauth

`albedo_oauth` provides device authorization and a loopback callback listener.
Callers supply provider details and token interpretation, while these modules
manage the OAuth flows:

- [`albedo_oauth/device`](src/albedo_oauth/device.gleam) defines `Flow`,
  `Authorization`, and typed errors. `authorize` obtains a device code, and
  `await_token` polls using supplied transport and wait callbacks.
- [`albedo_oauth/listener`](src/albedo_oauth/listener.gleam) exports `listen`,
  `port`, and `close` for a flow-owned callback listener with caller-supplied
  pages.
- `listener.answer_query` decodes an authorization response's query into fields,
  refusing one that repeats `code`, `state`, `error` or `iss`.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

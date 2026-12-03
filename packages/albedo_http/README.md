# albedo_http

`albedo_http` sends streaming and buffered HTTP requests with caller-supplied
routes, TLS roots, and admission checks. These public modules expose the client
API:

- [`albedo_http`](src/albedo_http.gleam) exposes `Options`, `open`,
  `open_method`, `receive`, and `close`. The calling process owns the
  connection.
- [`albedo_http/buffered`](src/albedo_http/buffered.gleam) exports `send` for
  whole responses and `locations` for redirect resolution.
- [`albedo_http/route`](src/albedo_http/route.gleam) defines direct and proxy
  routes.
- [`albedo_http/tls`](src/albedo_http/tls.gleam) defines the certificate trust
  input.
- [`albedo_http/body`](src/albedo_http/body.gleam) constructs deferred and
  digest body parts and materializes their bytes.

Connection pooling and socket modules remain internal transport code.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

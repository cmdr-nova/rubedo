# albedo_http

`albedo_http` sends streaming and buffered HTTP requests with caller-supplied
routes, TLS roots, and admission checks. These public modules expose the client
API:

- [`albedo_http`](src/albedo_http.gleam) exposes `Options`, `open`,
  `open_method`, `open_fresh`, `receive`, and `close`. The calling process owns
  the connection.
- [`albedo_http/buffered`](src/albedo_http/buffered.gleam) exports `send` for
  whole responses, `send_fresh` for one bounded request on a connection of its
  own, and `locations` for redirect resolution.
- [`albedo_http/route`](src/albedo_http/route.gleam) defines direct and proxy
  routes.
- [`albedo_http/tls`](src/albedo_http/tls.gleam) defines the certificate trust
  input.
- [`albedo_http/address`](src/albedo_http/address.gleam) parses a literal host,
  resolves a name, and gives the zone an address is in (public, private,
  loopback or another special-purpose range), for admission checks told the
  address a connection would reach or reached.
- [`albedo_http/body`](src/albedo_http/body.gleam) constructs deferred and
  digest body parts and materializes their bytes.

Connection pooling and socket modules remain internal transport code.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

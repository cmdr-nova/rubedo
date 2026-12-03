# albedo_web

`albedo_web` implements HTTP content negotiation and entity tags over plain
strings. Its modules export these helpers:

- [`albedo_web/accept`](src/albedo_web/accept.gleam) exports `Range`, `parse`,
  and `parse_range` for `Accept`-style headers.
- `media_quality` and `coding_quality` calculate the quality of an offered media
  type or content coding.
- [`albedo_web/etag`](src/albedo_web/etag.gleam) exports `strong` to derive an
  entity tag from a representation.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

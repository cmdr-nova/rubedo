# albedo_web

`albedo_web` implements HTTP content negotiation, entity tags, and byte range
selection over plain strings. Its modules export these helpers:

- [`albedo_web/accept`](src/albedo_web/accept.gleam) exports `Range`, `parse`,
  and `parse_range` for `Accept`-style headers.
- `media_quality` and `coding_quality` calculate the quality of an offered media
  type or content coding.
- [`albedo_web/etag`](src/albedo_web/etag.gleam) exports `strong` to derive an
  entity tag from a representation.
- [`albedo_web/byte_range`](src/albedo_web/byte_range.gleam) exports `select`,
  which reads a `Range` header against a representation's length as RFC 9110
  section 14 describes for a server that serves one range at a time. It returns
  `Whole` for a header the server may ignore, including more than one range,
  `Part` with inclusive bounds, or `Unsatisfiable` for a 416. The caller decides
  `If-Range`, because only it knows its validators.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

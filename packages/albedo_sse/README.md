# albedo_sse

`albedo_sse` parses Server-Sent Events incrementally from byte chunks under an
event-size limit. [`albedo_sse`](src/albedo_sse.gleam) exports these types and
parser functions:

- `Parser`, `Event`, and `Error` define parser state and results, and `new` sets
  the maximum event size.
- `feed` returns the next parser state and completed events, while `finish`
  flushes the final event at end of input.
- `last_event_id` and `retry` expose the stream's reconnection fields.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

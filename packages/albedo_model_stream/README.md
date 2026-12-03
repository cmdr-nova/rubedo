# albedo_model_stream

`albedo_model_stream` drives provider response reducers over a shared streaming
HTTP transport. Its modules expose these abstractions:

- [`albedo_model_stream`](src/albedo_model_stream.gleam) defines `Reducer` and
  `wrap` to turn protocol state transitions into model events and a completed
  turn.
- [`albedo_model_stream/http`](src/albedo_model_stream/http.gleam) defines
  `Exchange`, `Transport`, and `Wire` for connection options, framing, and
  response rules.
- `http.exchange` runs a streamed request, and `http.with_body` handles a
  whole-body response.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

# albedo_anthropic

`albedo_anthropic` encodes model requests and decodes streamed responses in the
Anthropic Messages format. Provider extensions supply authentication and
endpoint policy, while these modules handle encoding and streaming:

- [`albedo_anthropic/request`](src/albedo_anthropic/request.gleam) owns request
  encoding options and message conversion.
- [`albedo_anthropic/stream`](src/albedo_anthropic/stream.gleam) supplies the
  reducer for the shared model-stream transport.
- [`albedo_anthropic/thread`](src/albedo_anthropic/thread.gleam) selects a
  continuation's messages and replays the full request after a thread error:
  first as a create if it tried to continue, then without a thread if needed.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

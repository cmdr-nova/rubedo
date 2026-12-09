# albedo_anthropic

`albedo_anthropic` encodes model requests and decodes streamed responses in the
Anthropic Messages format. Provider extensions supply authentication and
endpoint policy, while these modules handle encoding and streaming:

- [`albedo_anthropic/request`](src/albedo_anthropic/request.gleam) owns request
  encoding options and message conversion.
- [`albedo_anthropic/stream`](src/albedo_anthropic/stream.gleam) supplies the
  reducer for the shared model-stream transport.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

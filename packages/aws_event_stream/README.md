# aws_event_stream

`aws_event_stream` decodes AWS event-stream frames incrementally and checks
their lengths, CRCs, and typed headers.

- [`aws_event_stream`](src/aws_event_stream.gleam) exposes `Decoder`, `Message`,
  `HeaderValue`, and typed frame and header errors.
- `new` and `new_with_limit` create a decoder. `feed` returns completed
  messages, and `finish` checks that input ended on a frame boundary.
- `string_header` and `payload_text` read message contents. `describe` formats
  frame errors.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

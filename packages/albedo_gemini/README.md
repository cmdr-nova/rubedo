# albedo_gemini

`albedo_gemini` encodes model requests and reduces Google generateContent
streams. Provider extensions choose the URL, authentication, and headers, while
these modules handle encoding, streaming, and error translation:

- [`albedo_gemini`](src/albedo_gemini.gleam) exports `encode_body` for
  provider-neutral requests.
- [`albedo_gemini/request`](src/albedo_gemini/request.gleam) also exposes
  `count_fields` for token-count requests.
- [`albedo_gemini/stream`](src/albedo_gemini/stream.gleam) exports `reducer`.
- [`albedo_gemini/refusal`](src/albedo_gemini/refusal.gleam) converts Google
  errors into typed model errors.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).

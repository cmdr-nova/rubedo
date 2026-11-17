# albedo_ext_vertex

`albedo_ext_vertex` connects Gemini profiles to Google Vertex AI using
Application Default Credentials.

- [`extension`](src/albedo_ext_vertex.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_vertex/extension.gleam) contributes the
  `google-vertex` model provider and fast-mode checks.
- The resolver constructs Gemini requests with project and location
  configuration and obtains account access for the upstream.
- The declaration requires the `models` catalog extension.

See [the auth reference](../../robot-docs/auth.md).

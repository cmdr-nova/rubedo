# albedo_ext_openai

`albedo_ext_openai` connects API-key profiles to OpenAI-compatible Responses and
Chat Completions endpoints.

- [`extension`](src/albedo_ext_openai.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_openai/extension.gleam) contributes the
  `openai` model provider, fast-mode checks, and model lookup and listing.
- `pool` constructs profile-bound key-account clients over the
  [shared OpenAI wire](../../packages/albedo_openai/README.md).
- The quota contribution resolves supported profile readings without adding an
  OAuth login contribution.

See [the auth reference](../../robot-docs/auth.md).

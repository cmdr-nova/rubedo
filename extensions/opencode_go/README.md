# albedo_ext_opencode_go

`albedo_ext_opencode_go` connects OpenCode Go accounts to its model gateway.

- [`extension`](src/albedo_ext_opencode_go.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_opencode_go/extension.gleam) contributes
  Console OAuth login, the `opencode-go` model provider, a model catalog, and
  quota reads.
- [`wire`](src/albedo_ext_opencode_go/wire.gleam) handles Chat Completions,
  Responses, Anthropic Messages, and Gemini routes.
- [`accounts`](src/albedo_ext_opencode_go/accounts.gleam) owns account selection
  and access for the provider's request pool.

See [the auth reference](../../robot-docs/auth.md).

# albedo_ext_claude

`albedo_ext_claude` connects Claude Code OAuth accounts or Console API keys to
Anthropic Messages.

- [`extension`](src/albedo_ext_claude.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_claude/extension.gleam) contributes login,
  the `anthropic` model provider, model lookup and listing, and fast-mode
  checks.
- It also contributes Claude web search, search settings, and account quota
  reads.
- [`accounts`](src/albedo_ext_claude/accounts.gleam) owns credential selection
  and recovery. Provider request handling stays in this extension.

See [the auth reference](../../robot-docs/auth.md).

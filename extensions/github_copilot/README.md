# albedo_ext_github_copilot

`albedo_ext_github_copilot` connects GitHub credentials to the Copilot model
API.

- [`extension`](src/albedo_ext_github_copilot.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_github_copilot/extension.gleam) contributes
  device login, the `github-copilot` model provider, and model catalogs.
- [`accounts`](src/albedo_ext_github_copilot/accounts.gleam) exchanges GitHub
  credentials for short-lived Copilot tokens and selects profile accounts.
- [`wire`](src/albedo_ext_github_copilot/wire.gleam) chooses each model's
  request protocol and provider-specific headers.

See [the auth reference](../../robot-docs/auth.md).

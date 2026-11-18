# albedo_ext_github_copilot

`albedo_ext_github_copilot` connects GitHub credentials to the Copilot model
API.

- [`extension`](src/albedo_ext_github_copilot.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_github_copilot/extension.gleam) contributes
  device login, the `github-copilot` model provider, and model catalogs.
- [`accounts`](src/albedo_ext_github_copilot/accounts.gleam) exchanges GitHub
  credentials for short-lived Copilot tokens and selects profile accounts.
- [`catalog`](src/albedo_ext_github_copilot/catalog.gleam) answers a model's
  limits and levels from models.dev and the account's own `/models` list, which
  wins where it speaks.
- [`wire`](src/albedo_ext_github_copilot/wire.gleam) chooses each model's
  request protocol and provider-specific headers.

See [the auth reference](../../robot-docs/auth.md).

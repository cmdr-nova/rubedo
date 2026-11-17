# albedo_ext_codex

`albedo_ext_codex` connects ChatGPT OAuth accounts to Codex model requests and
image generation.

- [`extension`](src/albedo_ext_codex.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_codex/extension.gleam) contributes login,
  the `codex` model provider, model catalogs, fast-mode checks, and account
  quota reads.
- It contributes ChatGPT web search and the image-generation driver with its
  settings.
- Cyber access and catalog callbacks check account and model eligibility.
  [`accounts`](src/albedo_ext_codex/accounts.gleam) owns account selection.

See [the auth reference](../../robot-docs/auth.md).

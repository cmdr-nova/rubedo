# albedo_ext_bedrock

`albedo_ext_bedrock` connects Claude profiles to Amazon Bedrock using AWS
signing or Bedrock API keys.

- [`extension`](src/albedo_ext_bedrock.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_bedrock/extension.gleam) contributes the
  `amazon-bedrock` model provider, catalog lookup, fast-mode checks, and profile
  reasoning and replay rules.
- Its resolver selects the Messages or Converse wire from the profile.
  `validate_api` accepts those two API names.
- `effective_base_url` resolves a configured endpoint or constructs one from the
  AWS region.

See [the auth reference](../../robot-docs/auth.md).

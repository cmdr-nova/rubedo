# Codex (`albedo_ext_codex`)

`"codex"` ([`extension.gleam`](src/albedo_ext_codex/extension.gleam), on by
default) connects ChatGPT Plus/Pro OAuth accounts to Codex model inference, web
search, image generation, and quota reads.

- **Requires**: `["openai"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelProviderPlugin` (`"codex"`), `CyberAccessPlugin`,
  `CyberCatalogPlugin`, `LoginPlugin`, `ModelsPlugin`, `SearchPlugin`,
  `SettingsPlugin` (`imagegen`), `ImagegenPlugin`, `QuotaPlugin`
  (`"openai-codex"`)

[`accounts.gleam`](src/albedo_ext_codex/accounts.gleam) handles multi-account
selection and quota lookup,
[`catalog.gleam`](src/albedo_ext_codex/catalog.gleam) fetches models over the
`codex` outbound route (supplementing missing limits from `models.dev`), and
[`imagegen.gleam`](src/albedo_ext_codex/imagegen.gleam) supplies the Codex image
generation driver with settings in
[`imagegen_config.gleam`](src/albedo_ext_codex/imagegen_config.gleam). Image
generation calls are not recorded in `provider_requests`, so spend and usage
totals omit image generation
([provider requests](../../robot-docs/provider-requests.md#image-generation),
[imagegen](../imagegen/README.md)).

See [authentication](../../robot-docs/auth.md).

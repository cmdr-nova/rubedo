# Exa (`albedo_ext_exa`)

`"exa"` ([`extension.gleam`](src/albedo_ext_exa/extension.gleam), on by default)
provides Exa Search API access as a web-search provider.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `SettingsPlugin` (`exa`), `SearchPlugin` (`"exa"`)

The search callback reads `exa.apiKey` from credentials, uses the configured
endpoint setting over the `exa` [outbound route](../../robot-docs/network.md),
and returns SDK search sources for [web search](../web_search/README.md).

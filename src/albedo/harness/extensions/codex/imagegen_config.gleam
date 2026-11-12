//// Codex service settings, retaining the existing web search preference.

import albedo/harness/sdk/settings
import gleam/dynamic/decode
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub type Config {
  Config(search_model: Option(String), endpoint: String, model: String)
}

pub fn section() -> settings.Section(Config) {
  let search =
    settings.optional_text(
      "searchModel",
      "Web search model",
      "The model web_search asks through this provider. Unset picks one from the provider's model list.",
    )
  let endpoint =
    settings.text(
      "imageEndpoint",
      "Image endpoint",
      "Codex Images service URL. Only the ChatGPT Codex service is supported; redirects are never followed.",
      "https://chatgpt.com/backend-api/codex",
    )
  let model =
    settings.text(
      "imageModel",
      "Image model",
      "The subscription-backed Images model.",
      "gpt-image-2",
    )
  settings.section(
    "codex",
    "ChatGPT provider (Codex)",
    settings.WebSearch,
    [settings.field(search), settings.field(endpoint), settings.field(model)],
    {
      use search <- settings.value(search)
      use endpoint <- settings.value(endpoint)
      use model <- settings.value(model)
      decode.success(Config(search, endpoint, model))
    },
    check,
  )
}

fn check(config: Config) -> Result(Config, String) {
  let valid = config.endpoint == "https://chatgpt.com/backend-api/codex"
  case valid && string.trim(config.model) != "" {
    True -> Ok(config)
    False ->
      Error(
        "imageEndpoint must be https://chatgpt.com/backend-api/codex; imageModel must be nonempty",
      )
  }
}

pub fn search_model() -> Option(String) {
  settings.load_section(section())
  |> result.map(fn(config) { config.search_model })
  |> result.unwrap(option.None)
}

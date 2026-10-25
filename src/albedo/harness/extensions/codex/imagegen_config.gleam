//// Codex service settings, retaining the existing web search preference.

import albedo/harness/settings
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import gleam/uri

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
      "Codex Images base URL. HTTPS, or loopback HTTP for tests; redirects are never followed.",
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
  let valid = case uri.parse(config.endpoint) {
    Ok(uri) -> {
      let host = uri.host
      let secure = uri.scheme == option.Some("https")
      let local =
        uri.scheme == option.Some("http")
        && list.contains(
          [
            option.Some("localhost"),
            option.Some("127.0.0.1"),
            option.Some("::1"),
          ],
          host,
        )
      let allowed = secure || local
      allowed
      && host != option.None
      && uri.userinfo == option.None
      && uri.query == option.None
      && uri.fragment == option.None
    }
    Error(_) -> False
  }
  case valid && string.trim(config.model) != "" {
    True -> Ok(config)
    False ->
      Error(
        "imageEndpoint must be HTTPS or loopback HTTP without credentials, query or fragment; imageModel must be nonempty",
      )
  }
}

pub fn search_model() -> Option(String) {
  settings.load_section(section())
  |> result.map(fn(config) { config.search_model })
  |> result.unwrap(option.None)
}

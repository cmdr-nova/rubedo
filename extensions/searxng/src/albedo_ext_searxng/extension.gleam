//// Search the user's SearXNG instance. No instance is chosen by default.

import albedo_ext_searxng/wire
import albedo_http/buffered
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/settings
import albedo_sdk/web_search
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri

fn config_section() -> settings.Section(Option(String)) {
  let endpoint =
    settings.optional_text(
      "endpoint",
      "Endpoint",
      "Base URL of your SearXNG instance, including any path prefix.",
    )
  settings.section(
    "searxng",
    "SearXNG web search",
    settings.WebSearch,
    [settings.field(endpoint)],
    settings.value(endpoint, decode.success),
    validate_endpoint,
  )
}

fn validate_endpoint(
  endpoint: Option(String),
) -> Result(Option(String), String) {
  case endpoint {
    None | Some("") -> Ok(None)
    Some(url) ->
      case uri.parse(url) {
        Ok(uri.Uri(
          scheme: Some(scheme),
          host: Some(host),
          userinfo: None,
          query: None,
          fragment: None,
          ..,
        ))
          if host != "" && { scheme == "https" || scheme == "http" }
        -> Ok(endpoint)
        _ ->
          Error(
            "searxng.endpoint must be an HTTP(S) base URL without credentials, query or fragment",
          )
      }
  }
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "searxng",
    "Web search through a configured SearXNG instance",
    [],
    [
      extension.SettingsPlugin(settings.declaration(config_section())),
      extension.SearchPlugin(web_search.Provider("searxng", "SearXNG", search)),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  use endpoint <- result.try(settings.load_section(config_section()))
  use base <- result.try(option.to_result(
    endpoint,
    "Set searxng.endpoint to your instance's base URL",
  ))
  use #(status, body) <- result.try(
    http.get_no_redirect(
      wire.search_url(base, query.text),
      [#("accept", "application/json")],
      buffered.Timeouts(30_000, 10_000),
    )
    |> result.replace_error("SearXNG could not be reached"),
  )
  wire.answer(status, body, query.limit)
}

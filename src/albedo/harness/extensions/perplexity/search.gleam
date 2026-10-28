//// Perplexity's Search API as a web search provider: ranked pages, each with
//// the text that page held for the query. It answers no prose of its own, so
//// the model's answer stands on the sources it is given.
////
//// The key is the same one the Agent API uses (see `albedo_perplexity`), which
//// is why the provider lives on the extension that owns Perplexity's sign-in.

import albedo/harness/settings
import albedo/harness/web_search
import albedo/text_scalars
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{None}
import gleam/result
import gleam/string

/// The page text asked for per result, in tokens. The Search API charges per
/// request rather than per token, so this only decides how much the model
/// reads.
const per_page_tokens = 4096

/// The most results one Search API request returns.
const result_limit = 20

fn endpoint() -> settings.Setting(String) {
  settings.text(
    "searchEndpoint",
    "Search API endpoint",
    "Base URL of the Perplexity Search API; searches POST to its /search.",
    "https://api.perplexity.ai",
  )
}

pub fn section() -> settings.Section(String) {
  settings.section(
    "perplexity",
    "Perplexity web search",
    settings.WebSearch,
    [settings.field(endpoint())],
    settings.value(endpoint(), decode.success),
    Ok,
  )
}

pub fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  let home = settings.home()
  use key <- result.try(native_key(home))
  use endpoint <- result.try(settings.load_section(section()))
  let body =
    json.object([
      #("query", json.string(query.text)),
      #("max_results", json.int(int.min(int.max(query.limit, 1), result_limit))),
      #("max_tokens_per_page", json.int(per_page_tokens)),
    ])
  use #(status, _, reply) <- result.try(
    post(
      string.remove_suffix(endpoint, "/") <> "/search",
      [#("authorization", "Bearer " <> key), #("accept", "application/json")],
      "application/json",
      json.to_string(body),
      60_000,
      10_000,
    )
    |> result.replace_error("Perplexity could not be reached"),
  )
  let reply = bit_array.to_string(reply) |> result.unwrap("")
  case status {
    200 -> {
      use sources <- result.map(
        json.parse(reply, decode.at(["results"], decode.list(source_decoder())))
        |> result.replace_error(
          "Perplexity answered with an unreadable result list",
        ),
      )
      web_search.Answer("", web_search.distinct(sources, query.limit))
    }
    401 | 403 ->
      Error("Perplexity refused the API key; add a new one in /login")
    429 -> Error("Perplexity rate limited the search: " <> detail(reply))
    _ ->
      Error(
        "Perplexity answered HTTP "
        <> int.to_string(status)
        <> ": "
        <> detail(reply),
      )
  }
}

fn detail(body: String) -> String {
  json.parse(body, decode.at(["error", "message"], decode.string))
  |> result.unwrap(body)
  |> string.trim
  |> text_scalars.take(300)
}

fn source_decoder() -> decode.Decoder(web_search.Source) {
  use url <- decode.field("url", decode.string)
  use title <- decode.optional_field(
    "title",
    url,
    decode.optional(decode.string) |> decode.map(option.unwrap(_, url)),
  )
  use snippet <- decode.optional_field(
    "snippet",
    "",
    decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
  )
  use published <- decode.optional_field(
    "date",
    None,
    decode.optional(decode.string),
  )
  decode.success(web_search.Source(title, url, string.trim(snippet), published))
}

@external(erlang, "albedo_perplexity", "key")
fn native_key(home: String) -> Result(String, String)

@external(erlang, "albedo_http", "post")
fn post(
  url: String,
  headers: List(#(String, String)),
  content_type: String,
  body: String,
  timeout_ms: Int,
  connect_ms: Int,
) -> Result(#(Int, Dynamic, BitArray), Dynamic)

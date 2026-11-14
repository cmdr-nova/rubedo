//// Claude models as the Anthropic Models API lists them for the signed-in
//// account, newest first, with their limits, image input, and efforts.
//// Nothing here names a model, so a new one appears once Anthropic lists it.

import albedo/harness/extensions/claude/accounts
import albedo/harness/sdk/credentials
import albedo/harness/sdk/file
import albedo/harness/sdk/http
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

pub type Model {
  Model(
    id: String,
    context: Option(Int),
    output: Option(Int),
    images: Bool,
    efforts: List(String),
    display_name: Option(String),
  )
}

/// Refetches the list now with the Claude subscription, or else with the
/// Console key of the first claude profile that sets one.
pub fn reload(home: String) -> Result(Nil, String) {
  use header <- result.try(
    case
      accounts.select(home, "", "")
      |> result.map(fn(stored) { credentials.value(stored).access })
    {
      Ok(access) -> Ok(#("authorization", "Bearer " <> access))
      Error(error) ->
        console_key(home)
        |> result.map(fn(key) { #("x-api-key", key) })
        |> result.replace_error(error)
    },
  )
  use rows <- result.try(fetch(header))
  save(home, normalize(rows))
}

/// The cached list, empty before the first fetch lands.
pub fn models(home: String) -> List(Model) {
  read_cache(home)
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, decode.list(model_decoder()))
    |> result.replace_error(Nil)
  })
  |> result.unwrap([])
}

/// Normalize upstream facts independently of the stricter disk decoder.
pub fn normalize(rows: List(Dynamic)) -> List(Model) {
  list.filter_map(rows, fn(row) {
    use id <- result.try(
      decode.run(row, decode.at(["id"], decode.string))
      |> result.replace_error(Nil),
    )
    case id {
      "" -> Error(Nil)
      _ ->
        Ok(Model(
          id,
          positive(row, "max_input_tokens"),
          positive(row, "max_tokens"),
          supported(row, ["capabilities", "image_input", "supported"]),
          efforts(row),
          decode.run(row, decode.at(["display_name"], decode.string))
            |> option.from_result,
        ))
    }
  })
}

/// Save normalized models in the existing cache format.
pub fn save(home: String, models: List(Model)) -> Result(Nil, String) {
  models
  |> json.array(encode_model)
  |> json.to_string
  |> write_cache(home, _)
}

fn encode_model(model: Model) -> json.Json {
  json.object([
    #("id", json.string(model.id)),
    #("display_name", json.nullable(model.display_name, json.string)),
    #("context", json.nullable(model.context, json.int)),
    #("output", json.nullable(model.output, json.int)),
    #("images", json.bool(model.images)),
    #("efforts", json.array(model.efforts, json.string)),
  ])
}

fn positive(row: Dynamic, field: String) -> Option(Int) {
  case decode.run(row, decode.at([field], decode.int)) {
    Ok(value) if value > 0 -> Some(value)
    _ -> None
  }
}

fn supported(row: Dynamic, path: List(String)) -> Bool {
  decode.run(row, decode.at(path, decode.bool)) == Ok(True)
}

fn efforts(row: Dynamic) -> List(String) {
  case supported(row, ["capabilities", "effort", "supported"]) {
    False -> []
    True ->
      decode.run(
        row,
        decode.at(
          ["capabilities", "effort"],
          decode.dict(decode.string, decode.dynamic),
        ),
      )
      |> result.map(dict.to_list)
      |> result.unwrap([])
      |> list.filter_map(fn(entry) {
        let #(level, detail) = entry
        case level != "supported" && supported(detail, ["supported"]) {
          True -> Ok(level)
          False -> Error(Nil)
        }
      })
      |> list.sort(fn(left, right) {
        case int.compare(effort_rank(left), effort_rank(right)) {
          order.Eq -> string.compare(left, right)
          ordering -> ordering
        }
      })
  }
}

fn effort_rank(level: String) -> Int {
  case level {
    "minimal" -> 0
    "low" -> 1
    "medium" -> 2
    "high" -> 3
    "xhigh" -> 4
    "max" -> 5
    _ -> 6
  }
}

fn model_decoder() -> decode.Decoder(Model) {
  use id <- decode.field("id", decode.string)
  use context <- decode.optional_field(
    "context",
    None,
    decode.optional(decode.int),
  )
  use output <- decode.optional_field(
    "output",
    None,
    decode.optional(decode.int),
  )
  use images <- decode.optional_field("images", False, decode.bool)
  use efforts <- decode.optional_field(
    "efforts",
    [],
    decode.list(decode.string),
  )
  use display_name <- decode.optional_field(
    "display_name",
    None,
    decode.optional(decode.string),
  )
  decode.success(Model(id, context, output, images, efforts, display_name))
}

fn read_cache(home: String) -> Result(BitArray, Nil) {
  file.home_read(home, "claude-models.json")
}

/// A thousand models a page; more pages than this is a runaway cursor, and
/// the rows gathered so far are kept.
const max_pages = 10

/// Every page of the list, asked with one credential header. A bearer token
/// is a Claude Code subscription, which the API accepts only with the OAuth
/// beta.
fn fetch(header: #(String, String)) -> Result(List(Dynamic), String) {
  let headers = [
    header,
    #("anthropic-version", "2023-06-01"),
    #("accept", "application/json"),
    #("user-agent", "albedo"),
  ]
  let headers = case header.0 {
    "authorization" ->
      list.append(headers, [#("anthropic-beta", "oauth-2025-04-20")])
    _ -> headers
  }
  pages(headers, "", max_pages, [])
}

fn pages(
  headers: List(#(String, String)),
  after: String,
  left: Int,
  rows: List(Dynamic),
) -> Result(List(Dynamic), String) {
  use <- bool.guard(left == 0, Ok(rows))
  let url =
    "https://api.anthropic.com/v1/models?limit=1000"
    <> case after {
      "" -> ""
      _ -> "&after_id=" <> after
    }
  case http.get(url, headers, http.Timeouts(20_000, 10_000)) {
    Ok(#(200, body)) ->
      case json.parse_bits(body, page_decoder()) {
        Error(_) -> Error("Anthropic model list is not valid")
        Ok(Page(data:, next: "")) -> Ok(list.append(rows, data))
        Ok(Page(data:, next:)) ->
          pages(headers, next, left - 1, list.append(rows, data))
      }
    Ok(#(status, _)) ->
      Error("Anthropic model list returned HTTP " <> int.to_string(status))
    Error(_) -> Error("Anthropic model list request failed")
  }
}

/// One page of the list. `next` is the cursor to continue from: `last_id`
/// when `has_more` is exactly true and `last_id` is non-empty text, else "".
type Page {
  Page(data: List(Dynamic), next: String)
}

fn page_decoder() -> decode.Decoder(Page) {
  use data <- decode.field("data", decode.list(decode.dynamic))
  use more <- decode.optional_field(
    "has_more",
    False,
    decode.one_of(decode.bool, [decode.success(False)]),
  )
  use last <- decode.optional_field(
    "last_id",
    "",
    decode.one_of(decode.string, [decode.success("")]),
  )
  decode.success(
    Page(data:, next: case more {
      True -> last
      False -> ""
    }),
  )
}

fn write_cache(home: String, encoded: String) -> Result(Nil, String) {
  file.home_write(home, "claude-models.json", encoded)
  |> result.replace_error("could not save the Claude model list")
}

fn console_key(home: String) -> Result(String, Nil) {
  credentials.profiles(home).entries
  |> list.find(fn(profile) { profile.provider == "claude" && profile.key != "" })
  |> result.map(fn(profile) { profile.key })
}

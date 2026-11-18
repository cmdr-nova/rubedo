//// GitHub Copilot's catalog: models.dev's `github-copilot` namespace for
//// limits and efforts, and the account's own /models list for what it may pick.
//// It answers only for the Copilot API, or a base url a Copilot profile names,
//// so a shared model id elsewhere stays another catalog's to describe.
////
//// The list's window, output limit and levels overrule models.dev's, and
//// stand alone for a model models.dev lacks. Routing reads it in `wire`.

import albedo_bytes/digest
import albedo_ext_github_copilot/accounts
import albedo_ext_github_copilot/wire
import albedo_file
import albedo_http/buffered
import albedo_model as types
import albedo_models_dev as models
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/http
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/settings
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub const provider_name = "github-copilot"

/// What the account's list says about a model's limits, not its endpoints.
type Facts {
  Facts(
    context_tokens: Option(Int),
    max_output_tokens: Option(Int),
    /// Spelled as the API spells them.
    efforts: List(String),
  )
}

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  let listed =
    dict.get(saved_facts(settings.home(), url), wire.served_key(id))
    |> option.from_result
  use info <- option.then(
    case models.lookup_provider(provider_name, id), listed {
      Some(found), Some(facts) -> Some(with_listed_facts(found, facts))
      Some(found), None -> Some(found)
      None, Some(facts) -> Some(listed_model(id, facts))
      None, None -> None
    },
  )
  Some(
    extension.ModelInfo(
      ..info,
      provider: provider_name,
      endpoint: Some(url),
      environment: ["GITHUB_TOKEN"],
    ),
  )
}

/// A model models.dev has no row for, from the account's list alone.
fn listed_model(id: String, facts: Facts) -> extension.ModelInfo {
  extension.ModelInfo(
    ..extension.blank_model(id, provider_name),
    context_tokens: facts.context_tokens,
    max_output_tokens: facts.max_output_tokens,
    source: "the account's model list",
    efforts: types.parse_efforts(facts.efforts),
  )
}

/// `info` with the list's facts, which overrule the catalog's where stated.
fn with_listed_facts(
  info: extension.ModelInfo,
  facts: Facts,
) -> extension.ModelInfo {
  let merged =
    extension.ModelInfo(
      ..info,
      context_tokens: option.or(facts.context_tokens, info.context_tokens),
      max_output_tokens: option.or(
        facts.max_output_tokens,
        info.max_output_tokens,
      ),
      efforts: case types.parse_efforts(facts.efforts) {
        [] -> info.efforts
        efforts -> efforts
      },
    )
  case merged == info {
    True -> info
    False ->
      extension.ModelInfo(
        ..merged,
        source: info.source <> "; the account's model list",
      )
  }
}

/// The models the signed-in account may pick that can call tools, or
/// models.dev's list until the API answers.
fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  use <- bool.guard(provider != provider_name, extension.Unlisted)
  let home = settings.home()
  let url = option.unwrap(endpoint, "")
  let fallback = models.list(provider_name, None)
  case accounts.discovery(home, url, keys) {
    Ok(access) ->
      extension.Remote(
        access.session.endpoint
          <> "\u{0000}"
          <> accounts.identity(credentials.value(access.account)),
        fn() { models(home, url, keys) },
        fallback,
      )
    Error(_) -> extension.Local(fallback)
  }
}

fn models(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(List(String), String) {
  use access <- result.try(accounts.discovery(home, endpoint, keys))
  use #(status, body) <- result.try(http.get(
    access.session.endpoint <> "/models",
    accounts.headers(access.session.token, False),
    buffered.Timeouts(10_000, 5000),
  ))
  case status {
    200 -> {
      use ids <- result.map(chat_model_ids(body))
      save_endpoints(home, access.session.endpoint, listed_endpoints(body))
      save_facts(home, access.session.endpoint, listed_facts(body))
      ids
    }
    401 -> Error("GitHub Copilot refused the credential")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// The endpoints each model is served on, by `wire.served_key`, as the list's
/// `supported_endpoints` give them. A model whose row names none is left out.
fn listed_endpoints(body: BitArray) -> Dict(String, List(String)) {
  let row = {
    use id <- decode.field("id", decode.string)
    use endpoints <- decode.field(
      "supported_endpoints",
      decode.list(decode.string),
    )
    decode.success(#(wire.served_key(id), endpoints))
  }
  json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
  |> result.unwrap([])
  |> list.filter_map(fn(item) { decode.run(item, row) })
  |> dict.from_list
}

fn save_endpoints(
  home: String,
  api: String,
  endpoints: Dict(String, List(String)),
) -> Nil {
  let text =
    json.dict(endpoints, fn(id) { id }, json.array(_, json.string))
    |> json.to_string
  let _ =
    albedo_file.write_private(albedo_file.join(home, endpoints_file(api)), <<
      text:utf8,
    >>)
  Nil
}

/// What the last /models fetch from the Copilot API at `api` said each model
/// is served on; empty until one was fetched.
pub fn served_endpoints(
  home: String,
  api: String,
) -> Dict(String, List(String)) {
  albedo_file.read(albedo_file.join(home, endpoints_file(api)))
  |> result.try(fn(bytes) {
    json.parse_bits(
      bytes,
      decode.dict(decode.string, decode.list(decode.string)),
    )
    |> result.replace_error(Nil)
  })
  |> result.unwrap(dict.new())
}

/// One file per Copilot API endpoint, named by a hash of its url.
fn endpoints_file(api: String) -> String {
  "github-copilot-endpoints-"
  <> digest.hex(digest.sha256(<<string.trim(api):utf8>>))
  <> ".json"
}

/// The facts file for `api`, hashed like `endpoints_file`.
fn facts_file(api: String) -> String {
  "github-copilot-facts-"
  <> digest.hex(digest.sha256(<<string.trim(api):utf8>>))
  <> ".json"
}

/// What each row states about its model, by `wire.served_key`. Rows that state
/// nothing, or cannot be read, are left out.
fn listed_facts(body: BitArray) -> Dict(String, Facts) {
  json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
  |> result.unwrap([])
  |> list.filter_map(listed_facts_row)
  |> dict.from_list
}

fn listed_facts_row(item: Dynamic) -> Result(#(String, Facts), Nil) {
  use id <- result.try(
    decode.run(item, decode.at(["id"], decode.string))
    |> result.replace_error(Nil),
  )
  use <- bool.guard(id == "", Error(Nil))
  let facts =
    Facts(
      context_tokens: positive(item, [
        "capabilities", "limits", "max_context_window_tokens",
      ]),
      max_output_tokens: positive(item, [
        "capabilities", "limits", "max_output_tokens",
      ]),
      efforts: texts(item, ["capabilities", "supports", "reasoning_effort"]),
    )
  case facts == Facts(None, None, []) {
    True -> Error(Nil)
    False -> Ok(#(wire.served_key(id), facts))
  }
}

fn positive(row: Dynamic, path: List(String)) -> Option(Int) {
  case decode.run(row, decode.at(path, decode.int)) {
    Ok(limit) if limit > 0 -> Some(limit)
    _ -> None
  }
}

fn texts(row: Dynamic, path: List(String)) -> List(String) {
  decode.run(row, decode.at(path, decode.list(decode.string)))
  |> result.unwrap([])
}

/// The usable ids, sorted and deduplicated. Invalid JSON and a body without a
/// `data` list are both refused as the wrong shape.
fn chat_model_ids(body: BitArray) -> Result(List(String), String) {
  use rows <- result.try(
    json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
    |> result.replace_error("unexpected /models response shape"),
  )
  case
    list.filter_map(rows, model_id) |> list.sort(string.compare) |> list.unique
  {
    [] -> Error("endpoint listed no chat models")
    ids -> Ok(ids)
  }
}

fn model_id(row: Dynamic) -> Result(String, Nil) {
  // A disabled model or one that cannot call tools cannot run a session.
  use <- bool.guard(!usable_model(row), Error(Nil))
  use id <- result.try(
    decode.run(row, decode.at(["id"], decode.string))
    |> result.replace_error(Nil),
  )
  case id {
    "" -> Error(Nil)
    _ -> Ok(id)
  }
}

fn usable_model(row: Dynamic) -> Bool {
  case decode.run(row, decode.at(["policy", "state"], decode.string)) {
    Ok("disabled") -> False
    _ ->
      case
        decode.run(
          row,
          decode.at(["capabilities", "supports", "tool_calls"], decode.bool),
        )
      {
        Ok(False) -> False
        _ ->
          decode.run(row, decode.at(["model_picker_enabled"], decode.bool))
          != Ok(False)
      }
  }
}

/// What the last /models fetch from `api` said; empty until one ran.
fn saved_facts(home: String, api: String) -> Dict(String, Facts) {
  albedo_file.read(albedo_file.join(home, facts_file(api)))
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, decode.dict(decode.string, facts_decoder()))
    |> result.replace_error(Nil)
  })
  |> result.unwrap(dict.new())
}

fn save_facts(home: String, api: String, facts: Dict(String, Facts)) -> Nil {
  let text =
    json.dict(facts, fn(id) { id }, fn(facts) {
      json.object([
        #("context", json.nullable(facts.context_tokens, json.int)),
        #("output", json.nullable(facts.max_output_tokens, json.int)),
        #("efforts", json.array(facts.efforts, json.string)),
      ])
    })
    |> json.to_string
  let _ =
    albedo_file.write_private(albedo_file.join(home, facts_file(api)), <<
      text:utf8,
    >>)
  Nil
}

fn facts_decoder() -> decode.Decoder(Facts) {
  use context_tokens <- decode.optional_field(
    "context",
    None,
    decode.optional(decode.int),
  )
  use max_output_tokens <- decode.optional_field(
    "output",
    None,
    decode.optional(decode.int),
  )
  use efforts <- decode.optional_field(
    "efforts",
    [],
    decode.list(decode.string),
  )
  decode.success(Facts(context_tokens, max_output_tokens, efforts))
}

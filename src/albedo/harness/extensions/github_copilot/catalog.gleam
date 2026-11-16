//// GitHub Copilot's catalog: models.dev's `github-copilot` namespace for
//// limits and efforts, and the account's own /models list for what it may pick.
//// It answers only for the Copilot API, or a base url a Copilot profile names,
//// so a shared model id elsewhere stays another catalog's to describe.

import albedo/harness/extensions/github_copilot/accounts
import albedo/harness/extensions/github_copilot/wire
import albedo/harness/extensions/models/catalogue as models
import albedo/harness/sdk/credentials
import albedo/harness/sdk/extension
import albedo/harness/sdk/http
import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import albedo/harness/sdk/settings
import albedo_bytes/digest
import albedo_file
import albedo_http/buffered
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

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use found <- option.then(models.lookup_provider(provider_name, id))
  use <- bool.guard(!accounts.serves(settings.home(), url), None)
  Some(
    extension.ModelInfo(
      ..found,
      provider: provider_name,
      endpoint: Some(url),
      environment: ["GITHUB_TOKEN"],
    ),
  )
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
      save_endpoints(home, access.session.endpoint, listed_endpoints(body))
      chat_model_ids(body)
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

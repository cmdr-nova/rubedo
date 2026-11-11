//// Mistral's own API as a model provider, with an API key or the browser
//// sign-in Mistral Vibe uses, which mints one for a Le Chat Pro account.
////
//// Requests go to Chat Completions through the shared client under Mistral's
//// policy; `wire.gleam` reads thinking chunks and rewrites replayed history.
//// models.dev's `mistral` namespace answers what is known about each model,
//// its reasoning efforts included, and the picker lists the chat models the
//// API itself publishes.

import albedo/harness/extension
import albedo/harness/extensions/mistral/wire
import albedo/harness/extensions/models/extension as models
import albedo/harness/oauth
import albedo/harness/rotation
import albedo/harness/settings
import albedo/openai_api/types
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

const provider_name = "mistral"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Mistral models through Mistral's own API, with an API key or a browser sign-in to a Mistral account",
    ["models"],
    [
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.ModelProvider(
        provider_name,
        resolve,
        None,
      )),
    ],
    extension.no_initialise,
  )
}

pub fn login() -> oauth.Login {
  oauth.Login(
    provider_name,
    "sign in to mistral",
    "mints an api key for your mistral account",
    oauth.Model,
    provider_name,
    oauth.Device(native_device_start),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("Mistral uses browser sign-in") },
    account,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "Mistral",
    types.ChatCompletions,
  )
  let pool = pool(context.home, context.profile, context.session)
  use client <- result.map(pool.current())
  rotation.upstream(
    client.connection.base_url,
    client.connection.protocol,
    pool,
    client,
    fn(_, error) { explain(error) },
    fn(client) {
      native_label(context.home, context.profile, client.connection.api_key)
    },
    types.any_images,
  )
}

/// The profile's own key, pinned account or rotation, else the saved or
/// environment key.
pub fn pool(
  home: String,
  profile: String,
  session: String,
) -> rotation.Pool(wire.Client) {
  let session = case string.trim(session) {
    "" -> "albedo"
    id -> id
  }
  rotation.Pool(
    current: fn() {
      use #(endpoint, key) <- result.map(native_access(home, profile, session))
      wire.client(endpoint, key, session)
    },
    mark: fn(client, body) {
      native_limited(
        home,
        profile,
        client.connection.api_key,
        rotation.key_lasting(body),
      )
      |> rotation.mark_limit
    },
    same: fn(a, b) {
      a.connection.base_url == b.connection.base_url
      && a.connection.api_key == b.connection.api_key
    },
    stream: wire.stream,
    reject: fn(_) { Nil },
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.HttpError(401, _) | types.HttpError(403, _) ->
      Some(
        "Mistral rejected the credential; run /login to sign in again or save a Mistral API key",
      )
    types.HttpError(429, body) ->
      Some("Mistral rate limited this request: " <> detail(body))
    types.HttpError(404, _) -> unsupported_model()
    types.HttpError(400, body) ->
      case string.contains(string.lowercase(body), "invalid model") {
        True -> unsupported_model()
        False -> Some("Mistral refused this request: " <> detail(body))
      }
    types.HttpError(status, body) ->
      Some("Mistral error (" <> int.to_string(status) <> "): " <> detail(body))
    _ -> None
  }
}

fn unsupported_model() -> Option(String) {
  Some(
    "Mistral does not serve this model to this key; choose another in /model",
  )
}

/// Mistral's errors carry `message` at the top level: a string, or for a
/// refused field the validation detail, which is passed on as JSON.
fn detail(body: String) -> String {
  let message =
    decode.one_of(decode.at(["message"], decode.string), [
      decode.at(["message"], decode.dynamic)
        |> decode.map(fn(value) { json.to_string(types.encode_value(value)) }),
      decode.at(["error", "message"], decode.string),
    ])
  json.parse(body, message)
  |> result.unwrap(body)
  |> string.trim
}

/// Facts for a model at Mistral's endpoint, or at the endpoint a Mistral
/// profile names, from models.dev's `mistral` namespace. Elsewhere the same
/// id is another catalog's to describe.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  // An id models.dev's `mistral` namespace lacks needs no endpoint check, so a
  // turn on another provider's model does not load the native module.
  use found <- option.then(models.lookup_provider(provider_name, id))
  use <- bool.guard(!native_serves(settings.home(), url), None)
  Some(
    extension.ModelInfo(
      ..found,
      provider: provider_name,
      endpoint: Some(url),
      environment: ["MISTRAL_API_KEY"],
    ),
  )
}

/// The chat models the API lists, or models.dev's list without the
/// embedding, OCR, moderation and audio models until the API answers.
fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  use <- bool.guard(provider != "mistral", extension.Unlisted)
  let home = settings.home()
  let url = option.unwrap(endpoint, "")
  let fallback =
    models.list(provider_name, None)
    |> list.filter(fn(id) {
      !list.any(["embed", "ocr", "moderation", "voxtral"], fn(kind) {
        string.contains(id, kind)
      })
    })
  case native_listing(home, url) {
    Ok(key) -> extension.Remote(key, fn() { models(home, url) }, fallback)
    Error(Nil) -> extension.Local(fallback)
  }
}

@external(erlang, "albedo_mistral", "device_start")
fn native_device_start() -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
)

/// How /login names a saved key: its label, else its masked key.
fn account(credential: Dynamic) -> oauth.Account {
  case credential_text(credential, "apiKey") {
    "" -> oauth.Account("", "invalid Mistral account", "", False)
    key -> {
      let id = rotation.key_label(key)
      let label = case credential_text(credential, "label") {
        "" -> id
        label -> label
      }
      oauth.Account(id, label, "", oauth.selected(credential))
    }
  }
}

fn credential_text(credential: Dynamic, field: String) -> String {
  decode.run(credential, decode.at([field], decode.string)) |> result.unwrap("")
}

@external(erlang, "albedo_mistral", "access")
fn native_access(
  home: String,
  profile: String,
  session: String,
) -> Result(#(String, String), String)

@external(erlang, "albedo_mistral", "limited")
fn native_limited(
  home: String,
  profile: String,
  key: String,
  lasting: Bool,
) -> Result(rotation.Limited, String)

@external(erlang, "albedo_mistral", "label")
fn native_label(home: String, profile: String, key: String) -> String

@external(erlang, "albedo_mistral", "models")
fn native_models(
  home: String,
  endpoint: String,
) -> Result(#(Int, BitArray), String)

@external(erlang, "albedo_mistral", "listing")
fn native_listing(home: String, endpoint: String) -> Result(String, Nil)

@external(erlang, "albedo_mistral", "serves")
fn native_serves(home: String, endpoint: String) -> Bool

fn models(home: String, endpoint: String) -> Result(List(String), String) {
  use #(status, body) <- result.try(native_models(home, endpoint))
  case status {
    200 -> chat_model_ids(body)
    401 -> Error("Mistral refused the API key")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// The ids that chat and call tools, sorted and deduplicated. Invalid JSON and
/// a body without a `data` list are both refused as the wrong shape.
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
  // Embedding, OCR, moderation and audio models cannot run a session.
  let chats =
    decode.run(row, decode.at(["capabilities", "completion_chat"], decode.bool))
    == Ok(True)
  let calls_tools =
    decode.run(
      row,
      decode.at(["capabilities", "function_calling"], decode.bool),
    )
    == Ok(True)
  use <- bool.guard(!chats || !calls_tools, Error(Nil))
  use id <- result.try(
    decode.run(row, decode.at(["id"], decode.string))
    |> result.replace_error(Nil),
  )
  case id {
    "" -> Error(Nil)
    _ -> Ok(id)
  }
}

//// Perplexity as a model provider and as a web search backend, on one API key.
////
//// Models are the Agent API's, over the Responses protocol every other
//// endpoint here speaks, so a session replays across providers the usual way.
//// The model list is the one the Agent API itself publishes, and models.dev
//// still answers what it knows about each id. Searches go to the Search API;
//// see `search.gleam`.

import albedo/harness/extension
import albedo/harness/extensions/models/extension as models
import albedo/harness/extensions/perplexity/fast
import albedo/harness/extensions/perplexity/search
import albedo/harness/extensions/perplexity/wire
import albedo/harness/rotation
import albedo/harness/settings
import albedo/harness/web_search
import albedo/openai_api
import albedo/openai_api/types
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "perplexity"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "Perplexity Agent API models with an API key, and its Search API as a web search provider",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.ModelProvider(
        provider_name,
        resolve,
        Some(fast_mode),
      )),
      extension.SearchPlugin(web_search.Provider(
        provider_name,
        "Perplexity",
        search.search,
      )),
      extension.SettingsPlugin(settings.declaration(search.section())),
    ],
    extension.no_initialise,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  rotation.require_provider(
    context,
    provider_name,
    "Perplexity",
    types.Responses,
    fn() {
      let pool =
        pool_mode(context.home, context.profile, context.session, context.fast)
      use client <- result.try(pool.current())
      Ok(
        rotation.client_upstream(
          pool,
          client,
          fn(_, error) { explain(error) },
          fn(client) {
            native_label(context.home, context.profile, client.api_key)
          },
        ),
      )
    },
  )
}

/// Every id the Agent API lists is `trainer/model`, and models.dev describes it
/// under its trainer, so a Perplexity endpoint answers with the trainer's facts.
/// Its output ceiling matters: the Agent API refuses an `anthropic/*` request
/// without `max_output_tokens`.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use #(trainer, model) <- option.then(
    string.split_once(id, "/") |> option.from_result,
  )
  use found <- option.then(models.lookup_provider(trainer, model))
  use <- bool.guard(!native_serves(settings.home(), url), None)
  Some(
    extension.ModelInfo(
      ..found,
      model: id,
      provider: provider_name,
      endpoint: Some(url),
      environment: [],
    ),
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  let pool = pool(context.home, context.profile, context.session)
  case pool.current() {
    Error(reason) ->
      extension.FastUnknown(
        "could not select a Perplexity API key account: " <> reason,
      )
    Ok(_) ->
      case fast.supports(context.model) {
        True -> extension.FastAvailable(mode: fast.mode, source: fast.source)
        False ->
          extension.FastUnavailable(
            "Perplexity priority tier is documented only for listed Agent API models",
          )
      }
  }
}

/// The profile's pinned account, explicit rotation, or single plain key.
pub fn pool(
  home: String,
  profile: String,
  session: String,
) -> rotation.Pool(types.Client) {
  pool_mode(home, profile, session, False)
}

fn pool_mode(
  home: String,
  profile: String,
  session: String,
  fast_enabled: Bool,
) -> rotation.Pool(types.Client) {
  rotation.Pool(
    current: fn() {
      use #(endpoint, key) <- result.map(native_access(home, profile, session))
      // An agent run searches before it answers, so the wait for the first
      // event is longer than a plain completions request's.
      types.Client(
        ..openai_api.client(types.Responses, endpoint, key),
        timeout_ms: 180_000,
      )
    },
    mark: fn(client, body) {
      native_limited(home, profile, client.api_key, rotation.key_lasting(body))
      |> rotation.mark_limit
    },
    same: fn(a, b) { a.base_url == b.base_url && a.api_key == b.api_key },
    stream: fn(client, request, on_event) {
      wire.stream_for_mode(client, request, fast_enabled, on_event)
    },
    reject: fn(_) { Nil },
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.HttpError(401, _) | types.HttpError(403, _) ->
      Some(
        "Perplexity rejected the credential; run /login and save a Perplexity API key",
      )
    types.HttpError(402, _) ->
      Some("Perplexity says this account has no credit left; check its billing")
    types.HttpError(429, body) ->
      Some(
        "Perplexity rate limited this request: " <> rotation.error_message(body),
      )
    types.HttpError(404, _) -> unsupported_model()
    types.HttpError(400, body) ->
      case names_an_unsupported_model(body) {
        True -> unsupported_model()
        False -> Some("Perplexity refused this request: " <> detail(body))
      }
    types.HttpError(status, body) ->
      Some(
        "Perplexity error (" <> int.to_string(status) <> "): " <> detail(body),
      )
    _ -> None
  }
}

fn detail(body: String) -> String {
  rotation.error_message(body) |> string.trim
}

fn unsupported_model() -> Option(String) {
  Some("Perplexity does not serve this model; choose another in /model")
}

/// The Agent API answers `400 validation failed: model "…" is not supported`
/// for a model its catalog drops, where the model route answers `404`; both
/// mean the same thing to the person, so both name `/model`. Every other
/// `400` is passed on as the provider worded it.
fn names_an_unsupported_model(body: String) -> Bool {
  let message = rotation.error_message(body) |> string.lowercase
  string.contains(message, "model") && string.contains(message, "not supported")
}

/// The ids the Agent API lists at the profile's endpoint, for `/login` and the
/// model picker. An endpoint that cannot be reached leaves the picker to a
/// model id typed by hand.
fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  case provider, endpoint {
    // Only the endpoint a profile names is asked: guessing at the Agent API's
    // own would reach the network for a profile that named nothing.
    "perplexity", Some(url) -> {
      let home = settings.home()
      case native_listing(home, url) {
        Ok(key) -> extension.Remote(key, fn() { models(home, url) }, [])
        Error(Nil) -> extension.Unlisted
      }
    }
    _, _ -> extension.Unlisted
  }
}

@external(erlang, "albedo_perplexity", "access")
fn native_access(
  home: String,
  profile: String,
  session: String,
) -> Result(#(String, String), String)

@external(erlang, "albedo_perplexity", "limited")
fn native_limited(
  home: String,
  profile: String,
  key: String,
  lasting: Bool,
) -> Result(rotation.Limited, String)

@external(erlang, "albedo_perplexity", "label")
fn native_label(home: String, profile: String, key: String) -> String

@external(erlang, "albedo_perplexity", "models")
fn fetch_models(
  home: String,
  endpoint: String,
) -> Result(#(Int, BitArray), String)

@external(erlang, "albedo_perplexity", "serves")
fn native_serves(home: String, endpoint: String) -> Bool

@external(erlang, "albedo_perplexity", "listing")
fn native_listing(home: String, endpoint: String) -> Result(String, Nil)

fn models(home: String, endpoint: String) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch_models(home, endpoint))
  case status {
    200 -> model_ids(body)
    401 -> Error("Perplexity refused the API key")
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// A body without a `data` list is refused; rows without a string id are
/// skipped.
fn model_ids(body: BitArray) -> Result(List(String), String) {
  case json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic))) {
    Ok(rows) ->
      case listed_ids(rows) {
        [] -> Error("endpoint listed no models")
        ids -> Ok(ids)
      }
    Error(json.UnableToDecode(_)) -> Error("unexpected /models response shape")
    Error(_) -> Error("invalid JSON from /models")
  }
}

fn listed_ids(rows: List(Dynamic)) -> List(String) {
  rows
  |> list.filter_map(fn(row) {
    decode.run(row, decode.at(["id"], decode.string))
  })
  |> list.filter(fn(id) { id != "" })
  |> list.sort(string.compare)
  |> list.unique
}

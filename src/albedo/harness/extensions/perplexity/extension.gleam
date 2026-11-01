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
import gleam/int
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
      extension.ModelsPlugin(extension.ModelCatalog(
        // Every id this provider lists is one models.dev already describes
        // under whoever trained it, so lookups stay theirs.
        fn(_, _) { None },
        list_models,
        None,
      )),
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

/// Perplexity answers `400 validation failed: max_output_tokens is required
/// when using Anthropic models` to a request that names an `anthropic/*` model
/// without a cap, so a session that set none gets that model's own published
/// maximum. Every other model keeps the session's request: the provider's own
/// default is what albedo asks for everywhere else.
fn output_cap(request: types.Request) -> types.Request {
  case request.max_output_tokens, string.split_once(request.model, "/") {
    None, Ok(#("anthropic", model)) ->
      models.lookup_provider("anthropic", model)
      |> option.then(fn(info) { info.max_output_tokens })
      |> option.map(fn(tokens) {
        types.Request(..request, max_output_tokens: Some(tokens))
      })
      |> option.unwrap(request)
    _, _ -> request
  }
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
      wire.stream_for_mode(client, output_cap(request), fast_enabled, on_event)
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
        Ok(key) -> extension.Remote(key, fn() { native_models(home, url) }, [])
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
fn native_models(home: String, endpoint: String) -> Result(List(String), String)

@external(erlang, "albedo_perplexity", "listing")
fn native_listing(home: String, endpoint: String) -> Result(String, Nil)

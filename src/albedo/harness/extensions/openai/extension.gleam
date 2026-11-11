//// Generic OpenAI-compatible provider authentication and client construction.

import albedo/daemon/configuration
import albedo/harness/extension
import albedo/harness/extensions/openai/fast
import albedo/harness/rotation
import albedo/harness/settings
import albedo/openai_api
import albedo/openai_api/cost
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
import gleam/uri

type Config {
  Config(image_edge: Int)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "openai",
    "API-key authentication for OpenAI-compatible Responses and Chat Completions providers",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        fn(_, _) { None },
        list_models,
        None,
      )),
      extension.ModelProviderPlugin(extension.ModelProvider(
        "openai",
        resolve,
        Some(fast_mode),
      )),
    ],
    extension.no_initialise,
  )
}

/// The ids the profile's own endpoint lists at `/models`. Until it first
/// answers, the models.dev list stays in place.
fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  case provider, endpoint {
    "openai", Some(url) -> {
      let home = settings.home()
      case listing_key(home, url) {
        Ok(key) -> extension.Remote(key, fn() { models(home, url) }, [])
        Error(Nil) -> extension.Unlisted
      }
    }
    _, _ -> extension.Unlisted
  }
}

@external(erlang, "albedo_openai", "listing")
fn listing_key(home: String, endpoint: String) -> Result(String, Nil)

@external(erlang, "albedo_openai", "models")
fn fetch_models(
  home: String,
  endpoint: String,
) -> Result(#(Int, BitArray), String)

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != "openai", None)
  Some({
    use config <- result.try(configuration.settings(
      context.home,
      context.profile,
      config_decoder(),
    ))
    use <- bool.guard(
      config.image_edge < 1,
      Error("imageEdge in config.json must be a positive number of pixels"),
    )
    let pool =
      pool_mode(
        context.home,
        context.profile,
        context.session,
        context.protocol,
        context.fast,
      )
    use client <- result.map(pool.current())
    let upstream =
      rotation.client_upstream(
        pool,
        client,
        fn(_, error) { explain(error) },
        fn(client) {
          native_label(
            context.home,
            context.profile,
            client.base_url,
            client.api_key,
          )
        },
      )
    extension.Upstream(
      ..upstream,
      images: types.ImageLimits(
        int.min(config.image_edge, types.max_image_edge),
        None,
      ),
      output: output_ceiling(client.base_url),
    )
  })
}

/// OpenRouter skips every upstream whose own cap is below a request's output
/// limit, so a catalogued ceiling it was not asked for narrows the route; it
/// gets only a limit the caller names.
pub fn output_ceiling(base_url: String) -> extension.OutputCeiling {
  let host =
    uri.parse(base_url)
    |> result.map(fn(parsed) { option.unwrap(parsed.host, "") })
    |> result.unwrap("")
    |> string.lowercase
  case host == "openrouter.ai" || string.ends_with(host, ".openrouter.ai") {
    True -> extension.ProviderCeiling
    False -> extension.NoCeiling
  }
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  let pool =
    pool_mode(
      context.home,
      context.profile,
      context.session,
      context.protocol,
      context.fast,
    )
  case pool.current() {
    Error(reason) ->
      extension.FastUnknown(
        "could not select an OpenAI API key account to check its endpoint: "
        <> reason,
      )
    Ok(client) ->
      case fast.supports(context.model, client.base_url) {
        True -> extension.FastAvailable(mode: fast.mode, source: fast.source)
        False ->
          extension.FastUnavailable(
            "OpenAI Fast mode is documented only for listed models on https://api.openai.com/v1",
          )
      }
  }
}

/// The profile's chosen keys; a plain profile never includes sibling accounts.
pub fn pool(
  home: String,
  profile: String,
  session: String,
  protocol: types.Protocol,
) -> rotation.Pool(types.Client) {
  pool_mode(home, profile, session, protocol, False)
}

fn pool_mode(
  home: String,
  profile: String,
  session: String,
  protocol: types.Protocol,
  fast_enabled: Bool,
) -> rotation.Pool(types.Client) {
  rotation.Pool(
    current: fn() {
      use #(endpoint, key) <- result.map(native_access(home, profile, session))
      openai_api.client(protocol, endpoint, key)
    },
    mark: fn(client, body) {
      native_limited(
        home,
        profile,
        client.base_url,
        client.api_key,
        rotation.key_lasting(body),
      )
      |> rotation.mark_limit
    },
    same: fn(a, b) { a.base_url == b.base_url && a.api_key == b.api_key },
    stream: fn(client, request, on_event) {
      use request <- result.try(fast.request_for_mode(
        client.base_url,
        request,
        fast_enabled,
      ))
      openai_api.stream(client, request, on_event, cost.gateway)
    },
    reject: fn(_) { Nil },
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.HttpError(401, _) ->
      Some("The provider rejected this API key; update it in /login")
    types.HttpError(429, body) ->
      Some("Provider limit reached: " <> rotation.error_message(body))
    _ -> None
  }
}

@external(erlang, "albedo_openai", "access")
fn native_access(
  home: String,
  profile: String,
  session: String,
) -> Result(#(String, String), String)

@external(erlang, "albedo_openai", "limited")
fn native_limited(
  home: String,
  profile: String,
  endpoint: String,
  key: String,
  lasting: Bool,
) -> Result(rotation.Limited, String)

@external(erlang, "albedo_openai", "label")
fn native_label(
  home: String,
  profile: String,
  endpoint: String,
  key: String,
) -> String

fn config_decoder() -> decode.Decoder(Config) {
  // An endpoint that takes smaller images than albedo's own bound says so, and
  // images over it are refused or scaled like they are for Claude.
  use image_edge <- decode.optional_field(
    "imageEdge",
    None,
    decode.optional(decode.int),
  )
  decode.success(Config(option.unwrap(image_edge, types.max_image_edge)))
}

fn models(home: String, endpoint: String) -> Result(List(String), String) {
  use #(status, body) <- result.try(fetch_models(home, endpoint))
  case status {
    200 -> model_ids(body)
    _ -> Error("endpoint returned HTTP " <> int.to_string(status))
  }
}

/// A body without a `data` list is refused; rows without a string id are
/// skipped.
fn model_ids(body: BitArray) -> Result(List(String), String) {
  case json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic))) {
    Ok(rows) -> Ok(listed_ids(rows))
    Error(json.UnableToDecode(_)) -> Error("unexpected /models response shape")
    Error(_) -> Error("invalid JSON from /models")
  }
}

fn listed_ids(rows: List(Dynamic)) -> List(String) {
  rows
  |> list.filter_map(fn(row) {
    decode.run(row, decode.at(["id"], decode.string))
  })
  |> list.filter(is_chat_model)
  |> list.sort(string.compare)
  |> list.unique
}

// Keep non-chat entitlements out of every compatible endpoint's picker.
fn is_chat_model(id: String) -> Bool {
  let lowered = string.lowercase(id)
  id != "auto"
  && !list.any(
    ["audio", "tts", "realtime", "image", "wan", "asr", "livetranslate"],
    fn(marker) { string.contains(lowered, marker) },
  )
}

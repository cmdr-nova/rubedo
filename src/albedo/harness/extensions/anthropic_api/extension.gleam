//// API-key accounts for custom Anthropic Messages gateways.

import albedo/anthropic_api/request as messages
import albedo/harness/extensions/anthropic_api/accounts
import albedo/harness/extensions/anthropic_api/thinking
import albedo/harness/extensions/anthropic_api/wire
import albedo/harness/extensions/models/catalogue as models
import albedo/harness/sdk/extension
import albedo/harness/sdk/key_accounts
import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/rotation
import albedo/harness/sdk/settings
import albedo/openai_api
import albedo/openai_api/types
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn extension() -> extension.Extension {
  extension.Extension(
    "anthropic-api",
    "API-key authentication for custom Anthropic Messages gateways",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.ModelProviderPlugin(extension.ModelProvider(
        "anthropic-api",
        resolve,
        Some(fn(_) { extension.FastUnavailable(fast_error) }),
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  use url <- option.then(endpoint)
  use <- bool.guard(!accounts.owns_endpoint(settings.home(), url), None)
  let raw = models.lookup_provider("anthropic", thinking.claude_id(model))
  case raw {
    Some(info) -> {
      let efforts = thinking.supported_efforts(model, info.efforts)
      Some(extension.ModelInfo(..info, model: model, efforts: efforts))
    }
    None -> {
      let efforts = thinking.supported_efforts(model, [])
      case efforts {
        [] -> None
        _ ->
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "anthropic"),
              endpoint: Some(url),
              source: "Anthropic API thinking policy",
              efforts: efforts,
            ),
          )
      }
    }
  }
}

const fast_error = "Fast mode is not configured for the Anthropic API provider"

fn list_models(
  provider: String,
  endpoint: Option(String),
  keys: KeyEnvironment,
) -> extension.Listing {
  case provider {
    "anthropic-api" -> {
      let fallback = models.list("anthropic", endpoint)
      case endpoint {
        Some(url) ->
          case accounts.listing(settings.home(), url, keys) {
            extension.Remote(key, fetch, _) ->
              extension.Remote(key, fetch, fallback)
            _ -> extension.Local(fallback)
          }
        None -> extension.Local(fallback)
      }
    }
    _ -> extension.Unlisted
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    "anthropic-api",
    "Anthropic API",
    types.ChatCompletions,
  )
  use <- bool.guard(context.fast, Error(fast_error))
  use image_edge <- result.try(configuration.settings(
    context.home,
    context.profile,
    image_decoder(),
  ))
  use <- bool.guard(
    image_edge < 1,
    Error("imageEdge in config.json must be a positive number of pixels"),
  )
  let pool = pool(context.home, context.profile, context.session, context.keys)
  use connection <- result.map(pool.current())
  let upstream = key_accounts.upstream(pool, connection, explain)
  extension.Upstream(
    ..upstream,
    images: types.ImageLimits(
      int.min(image_edge, types.anthropic_images.max_edge),
      types.anthropic_images.max_images,
      types.anthropic_vision,
    ),
    output: extension.NoCeiling,
    cache_marks: messages.cache_marks(_, wire.cache_ttl_seconds),
    count: Some(key_accounts.count(pool, wire.count_endpoint, wire.count_body)),
  )
}

pub fn pool(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> rotation.Pool(key_accounts.Connection) {
  let account_profile =
    key_accounts.Profile(home, "anthropic-api", profile, keys)
  key_accounts.pool(
    fn() {
      use selected <- result.try(key_accounts.select(account_profile, session))
      case selected {
        Some(account) -> Ok(account)
        None -> Error("No API key for this profile. Add a key in /login")
      }
    },
    fn(account) {
      let endpoint = key_accounts.endpoint(account)
      let key = key_accounts.key(account)
      use <- bool.guard(
        !wire.valid_endpoint(endpoint) || !configuration.valid_api_key(key),
        Error("Anthropic API provider configuration is invalid. Run /login"),
      )
      Ok(openai_api.client(types.ChatCompletions, endpoint, key))
    },
    wire.stream,
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.Refused(types.CredentialRejected, ..) ->
      Some("The provider rejected this API key. Update it in /login")
    types.Refused(types.RateLimited(_), _, detail) ->
      Some("Provider limit reached: " <> detail)
    _ -> None
  }
}

fn image_decoder() -> decode.Decoder(Int) {
  use edge <- decode.optional_field(
    "imageEdge",
    None,
    decode.optional(decode.int),
  )
  decode.success(option.unwrap(edge, types.anthropic_images.max_edge))
}

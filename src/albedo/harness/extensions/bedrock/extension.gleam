//// Amazon Bedrock: Claude models through the bedrock-runtime or
//// bedrock-mantle Messages route. `baseUrl` picks the host explicitly
//// (needed for mantle, or a non-default partition); left unset, it
//// defaults to bedrock-runtime in `AWS_REGION`/`AWS_DEFAULT_REGION`/the
//// active `AWS_PROFILE`'s own region. Auth is a saved profile's `apiKey`,
//// else `AWS_BEARER_TOKEN_BEDROCK`, else
//// `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_SESSION_TOKEN`, else
//// `AWS_PROFILE`'s own `credential_process` or static keys. No sign-in
//// flow: create a profile with `"extension": "bedrock"` directly.

import albedo/anthropic_api/stream as messages_stream
import albedo/clock
import albedo/daemon/configuration
import albedo/harness/extension
import albedo/harness/extensions/bedrock/aws_profile
import albedo/harness/extensions/bedrock/converse_http
import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/extensions/bedrock/converse_wire
import albedo/harness/extensions/bedrock/fast
import albedo/harness/extensions/bedrock/profiles
import albedo/harness/extensions/bedrock/sigv4
import albedo/harness/extensions/bedrock/wire
import albedo/harness/extensions/models/extension as models
import albedo/harness/settings
import albedo/openai_api
import albedo/openai_api/cost
import albedo/openai_api/types
import gleam/bool
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

type Config {
  Config(base_url: String, api_key: String, api: String)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "bedrock",
    "AWS SigV4 or a Bedrock API key for Claude models on Amazon Bedrock (bedrock-runtime or bedrock-mantle)",
    ["models"],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        lookup,
        fn(_, _) { extension.Unlisted },
        None,
      )),
      extension.ModelProviderPlugin(extension.ModelProvider(
        "amazon-bedrock",
        resolve,
        Some(fast_mode),
      )),
    ],
    extension.no_initialise,
  )
}

/// Facts for a model at a Bedrock endpoint, from models.dev's
/// `amazon-bedrock` namespace under the id its ARN names, so an inference
/// profile ARN gets its model's limits.
fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use _ <- option.then(wire.target(url) |> option.from_result)
  use model <- option.then(profiles.catalogued_id(settings.home(), id))
  use found <- option.map(models.lookup_provider("amazon-bedrock", model))
  extension.ModelInfo(
    ..found,
    model: id,
    provider: "bedrock",
    endpoint: Some(url),
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  case configuration.settings(context.home, context.profile, config_decoder()) {
    Error(reason) -> extension.FastUnknown(reason)
    Ok(config) if config.api != "converse" ->
      extension.FastUnavailable(
        "Bedrock fast mode is implemented only for Converse latency-optimized inference",
      )
    Ok(config) -> {
      case effective_base_url(config.base_url, aws_profile.region()) {
        Ok(base_url) -> fast.capability(base_url, context.model)
        Error(reason) -> extension.FastUnknown(reason)
      }
    }
  }
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- bool.guard(context.provider != "bedrock", None)
  Some({
    use config <- result.try(configuration.settings(
      context.home,
      context.profile,
      config_decoder(),
    ))
    use base_url <- result.try(effective_base_url(
      config.base_url,
      aws_profile.region(),
    ))
    use _ <- result.try(validate_api(config.api))
    // Resolved before the session's catalogue lookup, which needs its model.
    profiles.resolve(
      context.home,
      context.model,
      fn() { authenticate(config) },
      clock.system_seconds(),
    )
    use _ <- result.try(
      case config.api {
        "converse" -> converse_wire.target(base_url)
        _ -> wire.target(base_url)
      }
      |> result.map_error(fn(error) {
        case error {
          types.InvalidRequest(message) -> message
          _ -> "invalid Bedrock endpoint"
        }
      }),
    )
    Ok(extension.Upstream(
      base_url,
      types.ChatCompletions,
      fn(request, on_event) {
        case config.api {
          "converse" -> {
            // Reject unsupported controls and invalid bodies before invoking
            // any credential process. The signed encoder repeats this local
            // encoding; no provider or credential probe is a preflight.
            use _ <- result.try(fast.validate(base_url, request, context.fast))
            use _ <- result.try(converse_wire.encode_body(request))
            use auth <- result.try(
              authenticate(config) |> result.map_error(types.InvalidRequest),
            )
            use exchange <- result.try(converse_wire.encode_for_mode(
              auth,
              base_url,
              clock.system_seconds(),
              request,
              context.fast,
            ))
            converse_http.exchange(
              exchange,
              converse_stream.reducer_for_model(request.model),
              on_event,
            )
          }
          _ -> {
            use <- bool.guard(
              context.fast,
              Error(types.InvalidRequest(
                "fast mode is not implemented for Bedrock Messages",
              )),
            )
            use auth <- result.try(
              authenticate(config) |> result.map_error(types.InvalidRequest),
            )
            use exchange <- result.try(wire.encode(
              auth,
              base_url,
              clock.system_seconds(),
              request,
            ))
            openai_api.exchange(
              exchange,
              messages_stream.reducer(request.model, request.tools, cost.none),
              on_event,
            )
          }
        }
      },
      explain,
      fn() { None },
      fn(_) { [] },
      case config.api {
        "converse" -> types.ImageLimits(8000, Some(20))
        _ -> types.anthropic_images
      },
      extension.NoCeiling,
    ))
  })
}

/// Saved profiles opt in explicitly; legacy profiles keep Messages.
pub fn validate_api(api: String) -> Result(Nil, String) {
  case api {
    "messages" | "converse" -> Ok(Nil)
    _ -> Error("Bedrock api must be messages or converse")
  }
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.InvalidRequest(message) -> Some(message)
    _ -> None
  }
}

/// `configured` as given, or — when blank — bedrock-runtime in `region`.
pub fn effective_base_url(
  configured: String,
  region: String,
) -> Result(String, String) {
  case string.trim(configured) {
    "" ->
      case region {
        "" ->
          Error(
            "Bedrock provider needs baseUrl or an AWS region (AWS_REGION, AWS_DEFAULT_REGION, or AWS_PROFILE's own region), e.g. https://bedrock-runtime.us-east-1.amazonaws.com",
          )
        region -> Ok("https://bedrock-runtime." <> region <> ".amazonaws.com")
      }
    base_url -> Ok(base_url)
  }
}

fn authenticate(config: Config) -> Result(wire.Auth, String) {
  case string.trim(config.api_key) {
    "" ->
      case env("AWS_BEARER_TOKEN_BEDROCK") {
        "" -> {
          let access = env("AWS_ACCESS_KEY_ID")
          let secret = env("AWS_SECRET_ACCESS_KEY")
          case access == "" || secret == "" {
            False ->
              Ok(wire.SigV4(sigv4.Credentials(access, secret, session_token())))
            True ->
              aws_profile.resolve()
              |> result.map(wire.SigV4)
              |> result.map_error(fn(reason) {
                "Bedrock credentials missing; set apiKey, AWS_BEARER_TOKEN_BEDROCK, AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY, or an AWS_PROFILE the daemon can resolve ("
                <> reason
                <> ")"
              })
          }
        }
        bearer -> Ok(wire.Bearer(bearer))
      }
    key -> Ok(wire.Bearer(key))
  }
}

fn session_token() -> Option(String) {
  case env("AWS_SESSION_TOKEN") {
    "" -> None
    value -> Some(value)
  }
}

fn config_decoder() -> decode.Decoder(Config) {
  use base_url <- decode.optional_field("baseUrl", "", decode.string)
  use api_key <- decode.optional_field("apiKey", "", decode.string)
  use api <- decode.optional_field("api", "messages", decode.string)
  decode.success(Config(base_url, api_key, api))
}

@external(erlang, "albedo_daemon", "env")
fn env(name: String) -> String

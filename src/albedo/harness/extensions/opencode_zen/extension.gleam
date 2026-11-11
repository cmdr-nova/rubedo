//// OpenCode Zen provider over Chat Completions.
////
//// Zen serves one gateway's models, free tier included. A paid model goes out
//// with the profile's own key. A free-lane model is answered only for a
//// request shaped like the one OpenCode's own client sends: the client's
//// identity headers, a session id in the shape it mints, `stream: true`, and a
//// tool list that carries the names its agent sends (see
//// `shape_for_free_lane`). Everything else about the request, albedo's own
//// system prompt and tools included, is albedo's.

import albedo/harness/extension
import albedo/harness/extensions/opencode_zen/catalog
import albedo/harness/extensions/opencode_zen/wire
import albedo/harness/rotation
import albedo/openai_api
import albedo/openai_api/types
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "opencode-zen"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "OpenCode Zen gateway via its API key, with live model discovery, the free tier's `-free` models included",
    ["models"],
    [
      extension.ModelsPlugin(catalog.catalog()),
      extension.ModelProviderPlugin(extension.ModelProvider(
        provider_name,
        resolve,
        None,
      )),
    ],
    extension.no_initialise,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "OpenCode Zen",
    types.ChatCompletions,
  )
  use #(base_url, api_key) <- result.try(native_access(
    context.home,
    context.profile,
  ))
  case string.trim(base_url) {
    "" -> Error("OpenCode Zen base URL is invalid")
    _ -> {
      let client =
        wire.Client(
          openai_api.client(types.ChatCompletions, base_url, api_key),
          native_session(context.session),
          native_project(context.home),
          native_user_agent(),
        )
      Ok(upstream(client))
    }
  }
}

/// An upstream served by the shared OpenAI-compatible stream. `wire.stream`
/// chooses the lane for each request's model, so a request for another model
/// on this upstream still gets its own lane.
fn upstream(client: wire.Client) -> extension.Upstream {
  extension.Upstream(
    client.connection.base_url,
    client.connection.protocol,
    fn(request, on_event) { wire.stream(client, request, on_event) },
    explain,
    fn() { None },
    fn(_) { [] },
    types.any_images,
    extension.NoCeiling,
  )
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.HttpError(401, _) ->
      Some(
        "OpenCode Zen rejected the credential; save an API key for this profile or set OPENCODE_ZEN_API_KEY",
      )
    types.HttpError(403, body) ->
      Some(
        "OpenCode Zen refused this request"
        <> case string.contains(body, "FreeTierError") {
          True ->
            ": its free tier answers only a request shaped like OpenCode's own client — its identity headers, a `ses_` session id, streaming, and its tool names. Something in this request's shape was not accepted"
          False -> ": " <> rotation.error_message(body)
        },
      )
    types.HttpError(429, body) ->
      Some(
        "OpenCode Zen rate limited this request: "
        <> rotation.error_message(body),
      )
    types.HttpError(status, body) ->
      Some(
        "OpenCode Zen error ("
        <> int.to_string(status)
        <> "): "
        <> rotation.error_message(body),
      )
    _ -> None
  }
}

@external(erlang, "albedo_opencode_zen", "access")
fn native_access(
  home: String,
  profile: String,
) -> Result(#(String, String), String)

@external(erlang, "albedo_opencode_zen", "session")
fn native_session(seed: String) -> String

@external(erlang, "albedo_opencode_zen", "project")
fn native_project(home: String) -> String

@external(erlang, "albedo_opencode_zen", "user_agent")
fn native_user_agent() -> String

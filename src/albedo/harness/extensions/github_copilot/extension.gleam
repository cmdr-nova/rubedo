//// GitHub Copilot as a model provider: GitHub's device sign-in, a pasted
//// GitHub token, or GITHUB_TOKEN in the daemon's environment, over the Copilot
//// API. The Copilot API is undocumented; see robot-docs/auth.md.
////
//// A GitHub token is not the credential requests carry: the daemon mints a
//// short-lived Copilot token from it (native_access), so a session's client
//// holds that token and Copilot's own headers, and `wire.gleam` picks the
//// route each model is served on.

import albedo/harness/extension
import albedo/harness/extensions/github_copilot/catalog
import albedo/harness/extensions/github_copilot/wire
import albedo/harness/extensions/models/extension as models
import albedo/harness/oauth
import albedo/harness/rotation
import albedo/openai_api
import albedo/openai_api/types
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = catalog.provider_name

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "GitHub Copilot models over the Copilot API, through GitHub's device sign-in, a pasted GitHub token or GITHUB_TOKEN; gpt, claude, gemini, grok and mai-code models",
    ["models"],
    [
      extension.LoginPlugin(login()),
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

pub fn login() -> oauth.Login {
  oauth.Login(
    provider_name,
    "sign in to github copilot",
    "github · device code · uses your copilot subscription",
    oauth.Model,
    provider_name,
    oauth.Device(native_device_start),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("GitHub Copilot uses device authorization") },
    native_account,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "GitHub Copilot",
    types.ChatCompletions,
  )
  let pool = pool(context.home, context.profile, context.session)
  use client <- result.map(pool.current())
  rotation.client_upstream(
    pool,
    client,
    fn(client, error) {
      explain_key(context.home, context.profile, client, error)
    },
    fn(client) { native_label(context.home, context.profile, client.api_key) },
  )
}

/// A turn that sets no output limit gets the model's own ceiling. Copilot's
/// Anthropic route requires `max_tokens`, and its wire sends 8192 when the
/// request names none, whatever the model allows.
fn with_output_limit(request: types.Request) -> types.Request {
  case request.max_output_tokens {
    Some(_) -> request
    None ->
      types.Request(
        ..request,
        max_output_tokens: models.lookup_provider(
            catalog.provider_name,
            request.model,
          )
          |> option.then(fn(info) { info.max_output_tokens }),
      )
  }
}

/// The profile's pinned account, explicit rotation, or single plain credential.
pub fn pool(
  home: String,
  profile: String,
  session: String,
) -> rotation.Pool(types.Client) {
  rotation.Pool(
    current: fn() {
      use #(base_url, token) <- result.try(native_access(home, profile, session))
      case string.trim(base_url) {
        "" -> Error("GitHub Copilot has no API endpoint for this account")
        _ -> Ok(openai_api.copilot_client(base_url, token, session))
      }
    },
    mark: fn(client, body) {
      native_limited(home, profile, client.api_key, body)
      |> rotation.mark_limit
    },
    same: rotation.same_client,
    stream: fn(client, request, on_event) {
      wire.stream(client, with_output_limit(request), on_event)
    },
    reject: fn(client) { native_expire(home, client.api_key) },
  )
}

/// A 429 reaching here has already moved through the profile's rotation members
/// that have room.
pub fn explain_key(
  home: String,
  profile: String,
  client: types.Client,
  error: types.Error,
) -> Option(String) {
  case error {
    types.HttpError(429, body) ->
      case native_limited(home, profile, client.api_key, body) {
        Ok(limit) if limit.next != "" ->
          Some(rotation.next_turn_message(
            "GitHub Copilot limit reached until " <> limit.until,
            limit.next,
          ))
        _ -> explain(error)
      }
    _ -> explain(error)
  }
}

fn explain(error: types.Error) -> Option(String) {
  case error {
    types.HttpError(401, _) ->
      Some(
        "GitHub Copilot rejected this credential; run /login to sign in again, or check GITHUB_TOKEN",
      )
    types.HttpError(403, body) ->
      Some(with_detail(
        "GitHub Copilot refused this request (is the account entitled to the model?)",
        body,
      ))
    types.HttpError(404, _) ->
      Some("GitHub Copilot does not serve this model; choose another in /model")
    types.HttpError(429, body) ->
      Some(with_detail("GitHub Copilot request limit reached", body))
    types.HttpError(status, body) ->
      Some(with_detail(
        "GitHub Copilot error (" <> int.to_string(status) <> ")",
        body,
      ))
    _ -> None
  }
}

fn with_detail(prefix: String, body: String) -> String {
  case string.trim(rotation.error_message(body)) {
    "" -> prefix
    detail -> prefix <> ": " <> detail
  }
}

@external(erlang, "albedo_github_copilot", "device_start")
fn native_device_start() -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
)

@external(erlang, "albedo_github_copilot", "account")
fn native_account(credential: Dynamic) -> oauth.Account

@external(erlang, "albedo_github_copilot", "access")
fn native_access(
  home: String,
  profile: String,
  session: String,
) -> Result(#(String, String), String)

@external(erlang, "albedo_github_copilot", "label")
fn native_label(home: String, profile: String, token: String) -> String

@external(erlang, "albedo_github_copilot", "limited")
fn native_limited(
  home: String,
  profile: String,
  token: String,
  body: String,
) -> Result(rotation.Limited, String)

@external(erlang, "albedo_github_copilot", "expire")
fn native_expire(home: String, token: String) -> Nil

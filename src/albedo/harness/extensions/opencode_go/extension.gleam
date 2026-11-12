//// OpenCode Go subscription provider over Chat Completions, Responses,
//// Anthropic Messages, and Gemini wire formats.

import albedo/clock
import albedo/harness/credentials
import albedo/harness/extension
import albedo/harness/extensions/opencode_go/accounts
import albedo/harness/extensions/opencode_go/catalog
import albedo/harness/extensions/opencode_go/wire
import albedo/harness/oauth
import albedo/harness/rotation
import albedo/openai_api/types
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const provider_name = "opencode-go"

pub fn extension() -> extension.Extension {
  extension.Extension(
    provider_name,
    "OpenCode Go subscription provider via OpenCode Console OAuth or API key for Qwen, GLM, Kimi, DeepSeek, MiMo, MiniMax, Claude, GPT, Grok, and Gemini models; explicit account rotations hand off when a key is rate-limited",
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
    "add opencode go account",
    "qwen, glm, kimi, deepseek, mimo, minimax",
    oauth.Model,
    provider_name,
    oauth.Device(native_device_start),
    fn(_) { Ok("") },
    fn(_, _, _) { Error("OpenCode Go uses device authorization") },
    account,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    provider_name,
    "OpenCode Go",
    types.ChatCompletions,
  )
  let pool = pool(context.home, context.profile, context.session)
  use client <- result.map(pool.current())
  let upstream =
    rotation.upstream(
      client.client.connection.base_url,
      client.client.connection.protocol,
      pool,
      client,
      fn(client, error) {
        explain_key(context.home, context.profile, client, error)
      },
      fn(client) {
        rotation.key_label(accounts.access(credentials.value(client.account)))
      },
      types.any_images,
    )
  // Claude models are served on the Messages route, which caches only the
  // prefixes a request marks; the gateway's other routes cache on their own.
  extension.Upstream(..upstream, cache_marks: wire.cache_marks)
}

pub type Connection {
  Connection(account: credentials.Stored(accounts.Account), client: wire.Client)
}

/// The profile's pinned account, explicit rotation, or single plain credential.
pub fn pool(
  home: String,
  profile: String,
  session: String,
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() { connect(home, profile, session) },
    mark: fn(connection, body) {
      limited(home, profile, connection, body) |> rotation.mark_limit
    },
    same: fn(a, b) {
      rotation.same_client(a.client.connection, b.client.connection)
    },
    stream: fn(connection, request, on_event) {
      wire.stream(connection.client, request, on_event)
    },
    reject: fn(connection) {
      let _ = credentials.expire(connection.account)
      Nil
    },
  )
}

fn connect(
  home: String,
  profile: String,
  session: String,
) -> Result(Connection, String) {
  use account <- result.try(accounts.select(home, profile, session))
  let value = credentials.value(account)
  use base_url <- result.try(accounts.endpoint(home, profile, value))
  case base_url {
    "" -> Error("OpenCode Go base URL is invalid")
    _ -> {
      let session_id = case string.trim(session) {
        "" -> "opencode-go"
        id -> id
      }
      Ok(Connection(
        account,
        wire.client(
          base_url,
          accounts.access(value),
          session_id,
          accounts.org_id(value),
        ),
      ))
    }
  }
}

fn limited(
  home: String,
  profile: String,
  client: Connection,
  body: String,
) -> Result(rotation.Limited, Nil) {
  accounts.limited(home, profile, client.account, body)
  |> result.replace_error(Nil)
}

/// A 429 reaching here has already tried the profile's rotation members with room.
pub fn explain_key(
  home: String,
  profile: String,
  client: Connection,
  error: types.Error,
) -> Option(String) {
  case error {
    types.HttpError(429, body) ->
      case limited(home, profile, client, body) {
        Ok(limit) if limit.next != "" ->
          Some(rotation.next_turn_message(
            "OpenCode Go limit reached until " <> limit.until,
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
        "OpenCode Go rejected the credential; run /login to reconnect your OpenCode Go account or check OPENCODE_API_KEY",
      )
    types.HttpError(403, body) ->
      Some(with_detail("OpenCode Go access refused", body))
    types.HttpError(429, body) ->
      Some(with_detail("OpenCode Go request limit reached", body))
    types.HttpError(status, body) ->
      Some(with_detail(
        "OpenCode Go error (" <> int.to_string(status) <> ")",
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

@external(erlang, "albedo_opencode_go", "device_start")
fn native_device_start() -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
)

/// How /login names a stored account. The label and id stay native because
/// quota polling and credential resolution name accounts the same way.
fn account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.Account("", "invalid OpenCode Go account", "", False)
    Ok(_) ->
      oauth.Account(
        id: credential_identity(credential),
        label: account_label(credential),
        detail: oauth.limit_detail(credential, clock.system_ms()),
        selected: oauth.selected(credential),
      )
  }
}

@external(erlang, "albedo_opencode_go", "account_label")
fn account_label(credential: Dynamic) -> String

@external(erlang, "albedo_opencode_go", "credential_identity")
fn credential_identity(credential: Dynamic) -> String

//// ChatGPT Codex subscription provider layered on the OpenAI transport.

import albedo/clock
import albedo/harness/extension
import albedo/harness/extensions/codex/catalog
import albedo/harness/extensions/codex/imagegen
import albedo/harness/extensions/codex/imagegen_config
import albedo/harness/extensions/codex/search as codex_search
import albedo/harness/extensions/codex/wire
import albedo/harness/extensions/models/extension as models
import albedo/harness/oauth
import albedo/harness/rotation
import albedo/harness/settings
import albedo/harness/web_search
import albedo/openai_api/types
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const base_url = "https://chatgpt.com/backend-api"

const client_id = "app_EMoamEEZ73f0CkXaXp7hrann"

const scope =
  "openid profile email offline_access api.connectors.read api.connectors.invoke"

pub type Access {
  Access(token: String, account_id: String)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "codex",
    "ChatGPT Plus/Pro OAuth for Codex models with selectable, session-sticky multi-account selection that skips accounts past their usage limit",
    ["openai"],
    [
      extension.ModelProviderPlugin(extension.ModelProvider(
        "codex",
        resolve,
        Some(fast_mode),
      )),
      extension.CyberAccessPlugin(blue_mode),
      extension.CyberCatalogPlugin(blue_catalog),
      extension.LoginPlugin(login()),
      extension.ModelsPlugin(extension.ModelCatalog(lookup, list_models, None)),
      extension.SearchPlugin(web_search.Provider("codex", "ChatGPT", search)),
      extension.SettingsPlugin(settings.declaration(imagegen_config.section())),
      extension.ImagegenPlugin(
        imagegen.provider(fn(home, session, profile) {
          account(home, session, profile)
          |> result.map(fn(access) { #(access.token, access.account_id) })
        }),
      ),
    ],
    extension.no_initialise,
  )
}

/// What the ChatGPT backend reports about a model a Codex session uses;
/// models.dev fills in what it leaves out, such as the output limit.
fn lookup(
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  let at = option.unwrap(endpoint, base_url)
  use <- bool.guard(!string.starts_with(at, base_url), None)
  catalog.lookup(settings.home(), at, model)
  |> option.map(models.complete_model(_, Some(at)))
}

/// The models the ChatGPT backend offers the selected account. Each fetch also
/// rewrites the facts lookups read. Without a sign-in, the last list stays;
/// with neither, the picker shows only the profile's own model.
fn list_models(
  provider: String,
  _endpoint: Option(String),
) -> extension.Listing {
  case provider {
    "codex" -> {
      let home = settings.home()
      case account(home, "", "") {
        Ok(a) ->
          extension.Remote(
            a.account_id,
            fn() {
              catalog.reload(home, a.token, a.account_id)
              |> result.map(fn(_) { catalog.listed(home) })
            },
            catalog.listed(home),
          )
        Error(_) -> extension.Local(catalog.listed(home))
      }
    }
    _ -> extension.Unlisted
  }
}

/// `query` searched by the session's ChatGPT account, with the model the
/// `searchModel` setting names, else the account's first listed model.
fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  let home = settings.home()
  use access <- result.try(account(home, query.session, ""))
  use model <- result.try(search_model(home, access))
  // The Codex policy refuses a request without a session id.
  let session = case query.session {
    "" -> "web-search"
    session -> session
  }
  codex_search.run(client_for(access, session), model, query)
}

fn search_model(home: String, access: Access) -> Result(String, String) {
  use <- option.lazy_unwrap(imagegen_config.search_model() |> option.map(Ok))
  let _ = catalog.refresh(home, access.token, access.account_id)
  catalog.listed(home)
  |> list.first
  |> result.replace_error("ChatGPT lists no models for this account")
}

/// The Codex CLI browser flow. OpenAI allowlists the exact localhost:1455
/// redirect, so a busy port fails instead of moving.
fn login() -> oauth.Login {
  oauth.Login(
    "codex",
    "add chatgpt codex account",
    "supports multiple accounts",
    oauth.Model,
    "openai-codex",
    oauth.Callback("localhost", 1455, "/auth/callback", True),
    fn(grant) {
      oauth.authorize_url("https://auth.openai.com/api/accounts/authorize", [
        #("response_type", "code"),
        #("client_id", client_id),
        #("redirect_uri", grant.redirect),
        #("scope", scope),
        #("code_challenge", grant.challenge),
        #("code_challenge_method", "S256"),
        #("state", grant.state),
        #("id_token_add_organizations", "true"),
        #("codex_cli_simplified_flow", "true"),
        #("originator", "albedo"),
      ])
      |> Ok
    },
    fn(grant, code, _progress) {
      native_exchange(code, grant.verifier, grant.redirect)
    },
    login_account,
  )
}

fn fast_mode(context: extension.ModelContext) -> extension.FastMode {
  case account(context.home, context.session, context.profile) {
    Ok(access) ->
      catalog.fast_mode(
        context.home,
        access.token,
        access.account_id,
        context.model,
      )
    Error(reason) ->
      extension.FastUnknown(
        "could not select a ChatGPT account to verify fast mode: " <> reason,
      )
  }
}

fn blue_catalog(
  context: extension.ModelContext,
) -> Result(List(#(String, Option(Bool))), String) {
  use access <- result.try(account(
    context.home,
    context.session,
    context.profile,
  ))
  catalog.blue_statuses(context.home, access.token, access.account_id)
}

fn blue_mode(context: extension.ModelContext) -> Result(Bool, String) {
  use access <- result.try(account(
    context.home,
    context.session,
    context.profile,
  ))
  catalog.blue_model(
    context.home,
    access.token,
    access.account_id,
    context.model,
  )
}

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(context, "codex", "Codex", types.Responses)
  use access <- result.map(account(
    context.home,
    context.session,
    context.profile,
  ))
  // The list refreshes here, once per resolved session, and not in the rotation
  // pool: a pool reconnect is not a reason to reach the network again.
  catalog.refresh_later(context.home, access.token, access.account_id)
  let upstream =
    rotation.upstream(
      base_url,
      types.Responses,
      profile_pool_with_fast(
        context.home,
        context.session,
        context.profile,
        context.fast,
        context.cyber_access,
        // The ChatGPT backend names no charge.
        fn(client, request, on_event) { wire.stream(client, request, on_event) },
      ),
      client_for(access, context.session),
      fn(client, error) {
        profile_failure(context.home, context.profile, client, error)
      },
      account_label,
      types.any_images,
    )
  // The ChatGPT backend answers `Unsupported parameter: max_output_tokens`
  // and applies its own ceiling.
  extension.Upstream(..upstream, output: extension.ProviderCeiling)
}

/// The ChatGPT account this connection speaks for.
fn account_label(client: wire.Client) -> String {
  client.account_id
}

/// The session's current account as a client.
fn connect(
  home: String,
  session: String,
  profile: String,
) -> Result(wire.Client, String) {
  account(home, session, profile) |> result.map(client_for(_, session))
}

fn client_for(access: Access, session: String) -> wire.Client {
  wire.client(base_url, access.token, access.account_id, session)
}

fn account(
  home: String,
  session: String,
  profile: String,
) -> Result(Access, String) {
  native_access(home, session, profile)
}

/// The ChatGPT accounts in creds.json as a rotation pool. A usage limit is
/// lasting; a rate limit, including the edge's burst answer, is brief.
pub fn pool(
  home: String,
  session: String,
  fast: Bool,
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(wire.Client) {
  profile_pool_with_fast(home, session, "", fast, None, stream)
}

/// The profile's pinned account, explicit rotation, or single plain account.
pub fn profile_pool(
  home: String,
  session: String,
  profile: String,
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(wire.Client) {
  profile_pool_with_fast(home, session, profile, False, None, stream)
}

fn profile_pool_with_fast(
  home: String,
  session: String,
  profile: String,
  fast: Bool,
  cyber_access: Option(String),
  stream: fn(wire.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(wire.Client) {
  rotation.Pool(
    current: fn() { connect(home, session, profile) },
    mark: fn(client, body) {
      limited(home, profile, client, body) |> rotation.mark_limit
    },
    same: fn(a, b) { rotation.same_client(a.connection, b.connection) },
    stream: fn(client, request, on_event) {
      request_for_mode(home, client, request, fast)
      |> result.try(fn(request) {
        request_for_cyber(home, client, request, cyber_access)
      })
      |> result.try(fn(request) { stream(client, request, on_event) })
    },
    reject: fn(client) {
      case native_explicit_accounts(home, profile) {
        True -> {
          let _ = native_revoke(home, client.connection.api_key)
          Nil
        }
        False -> Nil
      }
    },
  )
}

fn request_for_mode(
  home: String,
  client: wire.Client,
  request: types.Request,
  fast: Bool,
) -> Result(types.Request, types.Error) {
  case fast {
    True ->
      case
        catalog.fast_mode(
          home,
          client.connection.api_key,
          client.account_id,
          request.model,
        )
      {
        extension.FastAvailable(mode, _) ->
          Ok(
            types.Request(
              ..request,
              options: types.Options(
                ..request.options,
                service_tier: Some(mode),
              ),
            ),
          )
        extension.FastUnavailable(reason) | extension.FastUnknown(reason) ->
          Error(types.InvalidRequest(
            "cannot use fast mode with selected ChatGPT account: " <> reason,
          ))
      }
    False ->
      Ok(
        types.Request(
          ..request,
          options: types.Options(..request.options, service_tier: None),
        ),
      )
  }
}

fn request_for_cyber(
  home: String,
  client: wire.Client,
  request: types.Request,
  intent: Option(String),
) -> Result(types.Request, types.Error) {
  request_for_cyber_with(home, client, request, intent, catalog.blue_model)
}

/// Per-attempt Blue gate; the verifier is injectable for offline rotation tests.
pub fn request_for_cyber_with(
  home: String,
  client: wire.Client,
  request: types.Request,
  intent: Option(String),
  verify: fn(String, String, String, String) -> Result(Bool, String),
) -> Result(types.Request, types.Error) {
  case intent {
    None ->
      Ok(
        types.Request(
          ..request,
          options: types.Options(..request.options, cyber_access: None),
        ),
      )
    Some("daybreak_blue") ->
      case
        verify(
          home,
          client.connection.api_key,
          client.account_id,
          request.model,
        )
      {
        Ok(eligible) ->
          case eligible {
            True ->
              Ok(
                types.Request(
                  ..request,
                  options: types.Options(
                    ..request.options,
                    cyber_access: Some("daybreak_blue"),
                  ),
                ),
              )
            False ->
              Error(types.InvalidRequest(
                "Daybreak Blue unavailable for attempted ChatGPT account/model",
              ))
          }
        Error(reason) ->
          Error(types.InvalidRequest(
            "cannot verify Daybreak Blue for attempted ChatGPT account: "
            <> reason,
          ))
      }
    _ -> Error(types.InvalidRequest("Daybreak Blue requires a Codex account"))
  }
}

/// Records the limit a 429 reports against this client's account.
fn limited(
  home: String,
  profile: String,
  client: wire.Client,
  body: String,
) -> Result(rotation.Limited, Nil) {
  native_limited(home, profile, client.connection.api_key, body)
  |> result.replace_error(Nil)
}

/// Explains a Codex failure that changes which account should be used.
///
/// A 401 means the ChatGPT sign-in was revoked or expired server-side;
/// refreshing cannot recover it. The account is removed from creds.json and the
/// message ends in "run /login", which clients treat as a prompt to sign in again.
///
/// A limit 429 marks the account limited until its reset. By the time this
/// explains one, the rotation has already tried every sibling with room.
pub fn account_failure(
  home: String,
  client: wire.Client,
  error: types.Error,
) -> Option(String) {
  profile_failure(home, "", client, error)
}

/// Explains a failure using only accounts the profile can request.
pub fn profile_failure(
  home: String,
  profile: String,
  client: wire.Client,
  error: types.Error,
) -> Option(String) {
  case error {
    types.HttpError(401, _) -> {
      use <- bool.guard(
        !native_explicit_accounts(home, profile),
        Some("ChatGPT sign-in was revoked; run /login"),
      )
      let message = case native_revoke(home, client.connection.api_key) {
        Ok("") -> "ChatGPT sign-in was revoked and has been removed"
        Ok(email) ->
          "ChatGPT sign-in for " <> email <> " was revoked and has been removed"
        Error(reason) ->
          "ChatGPT sign-in was revoked but could not be removed ("
          <> reason
          <> ")"
      }
      Some(message <> "; run /login")
    }
    types.HttpError(429, body) ->
      limited(home, profile, client, body)
      |> option.from_result
      |> option.map(limit_message)
    _ -> None
  }
}

fn limit_message(limit: rotation.Limited) -> String {
  let account = case limit.account {
    "" -> "this ChatGPT account"
    account -> account
  }
  let kind = case limit.lasting {
    True -> "usage limit"
    False -> "rate limit"
  }
  rotation.limit_message(
    "ChatGPT " <> kind <> " reached for " <> account <> " until " <> limit.until,
    limit.next,
    "no other ChatGPT account has usage left. Add one with /login or wait for the reset",
  )
}

@external(erlang, "albedo_openai_auth", "codex_exchange")
fn native_exchange(
  code: String,
  verifier: String,
  redirect: String,
) -> Result(Dict(String, Dynamic), String)

@external(erlang, "albedo_openai_auth", "codex_access")
fn native_access(
  home: String,
  session: String,
  profile: String,
) -> Result(Access, String)

@external(erlang, "albedo_openai_auth", "codex_explicit_accounts")
fn native_explicit_accounts(home: String, profile: String) -> Bool

@external(erlang, "albedo_openai_auth", "codex_revoke")
fn native_revoke(home: String, access: String) -> Result(String, String)

@external(erlang, "albedo_openai_auth", "codex_limited")
fn native_limited(
  home: String,
  profile: String,
  access: String,
  body: String,
) -> Result(rotation.Limited, String)

/// How /login lists a stored Codex account. Identity, email, account id and
/// plan come from native code because they read the access token's claims.
fn login_account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.Account("", "invalid chatgpt account", "", False)
    Ok(_) -> {
      let name = case native_email(credential), native_account_id(credential) {
        "", "" -> "chatgpt account"
        "", account_id -> account_id
        email, _ -> email
      }
      let label = case native_plan(credential) {
        "" -> name
        plan -> name <> " · " <> plan
      }
      oauth.Account(
        id: native_identity(credential),
        label:,
        detail: oauth.limit_detail(credential, clock.system_ms()),
        selected: oauth.selected(credential),
      )
    }
  }
}

@external(erlang, "albedo_openai_auth", "identity")
fn native_identity(credential: Dynamic) -> String

@external(erlang, "albedo_openai_auth", "email")
fn native_email(credential: Dynamic) -> String

@external(erlang, "albedo_openai_auth", "account_id")
fn native_account_id(credential: Dynamic) -> String

@external(erlang, "albedo_openai_auth", "plan")
fn native_plan(credential: Dynamic) -> String

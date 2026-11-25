//// Google Antigravity (Cloud Code Assist) OAuth provider. It translates
//// albedo requests and replay to Gemini's wire format over the OpenAI
//// transport, so history, projection, and tools stay provider-neutral.

import albedo_clock
import albedo_ext_antigravity/accounts
import albedo_ext_antigravity/catalog
import albedo_ext_antigravity/counter
import albedo_ext_antigravity/errors
import albedo_ext_antigravity/family
import albedo_ext_antigravity/generated/sql/counter_sql
import albedo_ext_antigravity/identity
import albedo_ext_antigravity/provision
import albedo_ext_antigravity/search as antigravity_search
import albedo_ext_antigravity/stream
import albedo_ext_antigravity/transfer
import albedo_ext_antigravity/wire
import albedo_model as types
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/google_oauth
import albedo_sdk/key_environment
import albedo_sdk/network_context
import albedo_sdk/oauth
import albedo_sdk/rotation
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/web_search
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

/// a 100 MB request carrying a 75 MiB WAV inline went through. nothing is
/// published, so clips keep 64 MiB of it.
const clip_budget = 67_108_864

/// Claude on Cloud Code Assist caps request bodies at 30.000 MB.
const claude_body_limit = 30_000_000

/// Leave room for text and tool declarations inside Claude's 30.000 MB cap.
const claude_clip_budget = 25_165_824

pub type Access {
  Access(token: String, project: String, email: String)
}

pub type Connection {
  Connection(account: credentials.Stored(accounts.Account), access: Access)
}

fn connection(account: credentials.Stored(accounts.Account)) -> Connection {
  let value = credentials.value(account)
  Connection(account, Access(value.tokens.access, value.project, value.email))
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "antigravity",
    "Google Antigravity OAuth for Gemini 3 and Claude through Cloud Code Assist, with session-sticky multi-account selection that moves past rate limits and spent quotas",
    [],
    [
      extension.CleanPlugin(counter_sql.delete_session),
      extension.TransferPlugin(transfer.adapter()),
      extension.LoginPlugin(login(google)),
      extension.ModelsPlugin(catalog.catalog()),
      extension.ModelProviderPlugin(extension.ModelProvider(
        "antigravity",
        resolve,
        None,
      )),
      extension.SearchPlugin(web_search.Provider(
        "antigravity",
        "Gemini",
        search,
      )),
      extension.SettingsPlugin(settings.declaration(search_settings())),
      extension.QuotaPlugin(accounts.quota_source()),
    ],
    extension.schema_initialise(counter_sql.initialise_schema),
    tables: counter.tables,
    uses: [],
  )
}

fn search_settings() -> settings.Section(Option(String)) {
  web_search.model_settings("antigravity", "Google Antigravity provider")
}

pub type Endpoints {
  Endpoints(token: String, userinfo: String, cloud_code: String)
}

const google =
  Endpoints(
    "https://oauth2.googleapis.com/token",
    "https://www.googleapis.com/oauth2/v1/userinfo?alt=json",
    catalog.endpoint,
  )

/// The Antigravity IDE's Google sign-in. Its loopback port is not allowlisted
/// per port, so a busy 51121 moves to an ephemeral one.
pub fn login(endpoints: Endpoints) -> oauth.Login {
  oauth.Login(
    "antigravity",
    "add google antigravity account",
    "gemini 3, claude",
    oauth.Model,
    "google-antigravity",
    oauth.Callback("127.0.0.1", 51_121, "/oauth-callback", False),
    fn(grant) {
      oauth.authorize_url("https://accounts.google.com/o/oauth2/v2/auth", [
        #("client_id", client_id()),
        #("response_type", "code"),
        #("redirect_uri", grant.redirect),
        #("scope", string.join(scopes, " ")),
        #("state", grant.state),
        #("access_type", "offline"),
        #("prompt", "consent"),
      ])
      |> Ok
    },
    fn(grant, code, progress) {
      exchange(code, grant.redirect, progress, endpoints)
    },
    account,
    Some(
      oauth.Terms(
        "Antigravity - Google account",
        "Google treats this sign-in as a terms violation",
        [
          "albedo signs in through Antigravity's own OAuth client, so Google sees Antigravity rather than albedo. Google's terms forbid using that sign-in from a third-party harness.",
          "There are documented Antigravity bans for this. Documented bans removed Antigravity access and not the whole Google account.",
        ],
      ),
    ),
  )
}

const scopes = [
  "https://www.googleapis.com/auth/cloud-platform",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/userinfo.profile",
  "https://www.googleapis.com/auth/cclog",
  "https://www.googleapis.com/auth/experimentsandconfigs",
]

fn resolve(
  context: extension.ModelContext,
) -> Option(Result(extension.Upstream, String)) {
  resolve_with(context, fn(exchange, reducer, on_event) {
    albedo_openai.exchange(
      exchange,
      network_context.transport(),
      reducer,
      on_event,
    )
  })
}

/// Sends one encoded exchange and reduces its response: the production send
/// is `albedo_openai.exchange` over the network transport.
pub type Send =
  fn(albedo_openai.Exchange, Reducer, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error)

/// `resolve` with `send` in place of the network, so a test sees each
/// exchange the encoder produced and answers it.
pub fn resolve_with(
  context: extension.ModelContext,
  send: Send,
) -> Option(Result(extension.Upstream, String)) {
  use <- rotation.require_provider(
    context,
    "antigravity",
    "Antigravity",
    types.ChatCompletions,
  )
  let meter = family.meter_of_id(context.model)
  use access <- result.map(connect(
    context.home,
    context.session,
    context.profile,
    Some(meter),
  ))
  upstream(
    context.storage,
    context.home,
    access,
    context.session,
    context.profile,
    catalog.model(context.home, context.model, context.effort),
    user_agent(context.home),
    send,
  )
}

/// `query` searched by the session's Google account, with the model the
/// `searchModel` setting names, else the first listed Gemini model, at its
/// lowest effort.
fn search(query: web_search.Query) -> Result(web_search.Answer, String) {
  let home = settings.home()
  // Signed out fails here, before listing models can reach the network.
  use access <- result.try(connect(home, query.session, "", Some("gemini")))
  use model <- result.try(case web_search.configured_model(search_settings()) {
    Some(model) -> Ok(model)
    None ->
      extension.listed(
        "antigravity",
        // This catalog reads no key accounts.
        catalog.catalog().list("antigravity", None, key_environment.empty()),
      )
      |> list.find(string.starts_with(_, "gemini"))
      |> result.replace_error("Antigravity lists no Gemini model")
  })
  use reservation <- result.try(counter.reserve(query.storage, query.session))
  antigravity_search.run(
    wire.Context(
      access.access.token,
      access.access.project,
      query.session,
      catalog.model(home, model, Some(types.Low)),
      user_agent(home),
      albedo_clock.system_ms(),
      reservation.index,
      reservation.trajectory,
    ),
    query,
  )
}

pub type Limited =
  accounts.Limited

/// The session's current account.
fn connect(
  home: String,
  session: String,
  profile: String,
  meter: Option(String),
) -> Result(Connection, String) {
  accounts.select(home, session, profile, meter) |> result.map(connection)
}

/// Streams on `access`, and on sibling Google accounts when it hits a limit.
/// It counts nothing: Cloud Code Assist's `v1internal:countTokens` is
/// Gemini CLI's call and no documented Antigravity API, and a client that
/// calls it risks the account's suspension, so `count` stays None.
fn upstream(
  scope: storage.Storage,
  home: String,
  access: Connection,
  session: String,
  profile: String,
  model: catalog.Model,
  user_agent: String,
  send_exchange: Send,
) -> extension.Upstream {
  let meter = catalog.meter(model)
  rotation.upstream(
    catalog.endpoint,
    types.ChatCompletions,
    profile_pool(
      home,
      session,
      profile,
      Some(meter),
      fn(access, request, on_event) {
        let request = catalog.within_tiers(home, model.id, request)
        let resolved_model =
          wire.last_variant(model, request)
          |> option.unwrap(model.id)
          |> catalog.resolve_variant(home, _, request.options.effort)
        let context =
          wire.Context(
            access.token,
            access.project,
            session,
            resolved_model,
            user_agent,
            albedo_clock.system_ms(),
            0,
            "",
          )
        let send = fn(replay) {
          use reservation <- result.try(case request.options.purpose {
            types.SessionTitle -> Ok(counter_sql.ReservationRow("", 0))
            types.GeneralRequest ->
              counter.reserve(scope, session)
              |> result.map_error(types.InvalidRequest)
          })
          use exchange <- result.try(wire.encode_with(
            wire.Context(
              ..context,
              request_index: reservation.index,
              trajectory: reservation.trajectory,
            ),
            request,
            [],
            replay,
          ))
          use _ <- result.try(case catalog.family(model) {
            family.Claude -> {
              let bytes = string_tree.byte_size(exchange.body)
              case bytes > claude_body_limit {
                True ->
                  Error(types.Refused(
                    types.ContextTooLong,
                    None,
                    "The message size ("
                      <> int.to_string(bytes)
                      <> " bytes) exceeds 30.000MB limit.",
                  ))
                False -> Ok(Nil)
              }
            }
            family.Gemini | family.GptOss -> Ok(Nil)
          })
          send_exchange(exchange, stream.reducer(resolved_model), on_event)
        }
        // Earlier turns of another effort tier replay their signatures to
        // keep the cached prefix. Should Google ever refuse those, the
        // request goes once more with them sent portably.
        case send(wire.AcrossEfforts) {
          Error(types.Refused(types.ReplayRejected, ..)) as refused ->
            case wire.crosses_efforts(context, request) {
              True -> send(wire.ExactVariant)
              False -> refused
            }
          outcome -> outcome
        }
      },
    ),
    access,
    fn(access, error) {
      explain_fallback(home, profile, access, error, Some(meter))
    },
    // The Google account's email; blank credentials report no account.
    fn(access) { access.access.email },
    case catalog.family(model) {
      family.Claude ->
        types.ImageLimits(
          ..types.anthropic_images,
          clip_budget: claude_clip_budget,
        )
      family.Gemini ->
        types.ImageLimits(
          types.max_image_edge,
          None,
          types.gemini_vision,
          types.gemini_clips,
          True,
          clip_budget,
          types.max_clip_bytes,
          types.full_fidelity,
        )
      family.GptOss ->
        types.ImageLimits(
          types.max_image_edge,
          None,
          types.openai_vision,
          [],
          False,
          types.request_clip_budget,
          types.max_clip_bytes,
          types.full_fidelity,
        )
    },
  )
}

/// The Google accounts in creds.json as a rotation pool. A spent quota is
/// lasting; a rate limit is brief. A model out of capacity for everyone is not
/// an account's limit, so it waits without moving the session.
pub fn pool(
  home: String,
  session: String,
  stream: fn(Access, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  profile_pool(home, session, "", None, stream)
}

pub fn pool_for_model(
  home: String,
  session: String,
  model: String,
  stream: fn(Access, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  profile_pool(home, session, "", Some(family.meter_of_id(model)), stream)
}

fn profile_pool(
  home: String,
  session: String,
  profile: String,
  meter: Option(String),
  stream: fn(Access, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() { connect(home, session, profile, meter) },
    mark: fn(access, limit) {
      case limited(home, profile, access, limit, meter) {
        Ok(limit) ->
          Some(rotation.Marked(
            case limit.lasting {
              True -> types.Lasting
              False -> types.Brief
            },
            room: limit.next != "",
          ))
        Error(_) -> None
      }
    },
    same: fn(a, b) { a.access.token == b.access.token },
    stream: fn(connection, request, on_event) {
      stream(connection.access, request, on_event)
    },
    reject: fn(access) { accounts.expire(access.account) },
  )
}

fn limited(
  home: String,
  profile: String,
  access: Connection,
  limit: types.RateLimit,
  fallback_meter: Option(String),
) -> Result(Limited, Nil) {
  accounts.mark(home, profile, access.account, limit, fallback_meter)
  |> result.replace_error(Nil)
}

pub fn explain(
  home: String,
  profile: String,
  access: Connection,
  error: types.Error,
) -> Option(String) {
  explain_fallback(home, profile, access, error, None)
}

fn explain_fallback(
  home: String,
  profile: String,
  access: Connection,
  error: types.Error,
  fallback_meter: Option(String),
) -> Option(String) {
  let account = case access.access.email {
    "" -> "this Google account"
    email -> email
  }
  case error {
    types.Refused(types.CredentialRejected, ..) -> {
      accounts.expire(access.account)
      Some(
        "Antigravity rejected the sign-in for "
        <> account
        <> "; send your message again to refresh it, or run /login",
      )
    }
    types.Refused(types.RateLimited(limit), _, detail) ->
      case limited(home, profile, access, limit, fallback_meter) {
        Ok(limit) -> Some(limit_message(account, limit))
        Error(_) -> Some("Cloud Code Assist API error (429): " <> detail)
      }
    types.Refused(types.AccountBlocked(types.Suspended(message, appeal)), ..) -> {
      let suspension = errors.Suspension(message, appeal)
      Some(suspended(
        account,
        suspension,
        accounts.suspend(home, profile, access.account, suspension),
      ))
    }
    types.Refused(types.AccountBlocked(types.NeedsVerification(url)), ..) ->
      Some(
        "Google requires account verification for "
        <> account
        <> ". Visit "
        <> url
        <> ", then send your message again",
      )
    types.Refused(_, Some(status), detail) ->
      Some(
        "Cloud Code Assist API error ("
        <> int.to_string(status)
        <> "): "
        <> detail,
      )
    _ -> None
  }
}

/// Google's own words and appeal link, shown once: the account is marked, so
/// later turns go to the `next` account or fail without reaching Google.
fn suspended(
  account: String,
  suspension: errors.Suspension,
  next: Result(String, Nil),
) -> String {
  let after = case next {
    Error(_) ->
      " albedo could not record the suspension, so it may try this account again."
    Ok("") ->
      " albedo will not use it until you sign in again with /login after Google restores it."
    Ok(next) ->
      " albedo will not use it until you sign in again with /login after Google restores it; the next turn will use "
      <> next
      <> "."
  }
  let said = case suspension.message {
    "" -> ""
    message -> " Google says: " <> message
  }
  let appeal = case suspension.appeal {
    "" -> ""
    url -> " Appeal form: " <> url
  }
  // Google's words and the link come last: a short view keeps the end.
  "Google suspended Antigravity for "
  <> account
  <> " for a Terms of Service violation."
  <> after
  <> said
  <> appeal
}

/// By the time this explains a limit, the rotation has already tried every
/// sibling with room.
fn limit_message(account: String, limit: Limited) -> String {
  let kind = case limit.lasting {
    True -> "quota exhausted"
    False -> "rate limited"
  }
  case limit.meter {
    "" ->
      rotation.limit_message(
        "Antigravity " <> kind <> " for " <> account <> " until " <> limit.until,
        limit.next,
        none_left(account, limit, ""),
      )
    meter -> {
      let title = accounts.meter_title(meter)
      let head =
        "Antigravity "
        <> title
        <> " "
        <> kind
        <> " for "
        <> account
        <> " until "
        <> limit.until
        <> " (its "
        <> meter
        <> " meter)"
      rotation.limit_message(
        head,
        limit.next,
        none_left(account, limit, " on the " <> title <> " meter"),
      )
    }
  }
}

/// What to do when no sibling can take over. A pinned profile names the
/// account it is confined to and points at the picker: resending would only
/// reach the same account again.
fn none_left(account: String, limit: Limited, where: String) -> String {
  case limit.pinned {
    True ->
      "this profile is pinned to "
      <> account
      <> ", so no other Google account can take over: pick another one with /login"
    False ->
      "no other Google account has room"
      <> where
      <> "."
      <> limit.sibling_status
      <> case limit.soon {
        True -> " Wait for the reset, or add an account with /login"
        False -> " Add one with /login or wait for the reset"
      }
  }
}

fn user_agent(home: String) -> String {
  identity.user_agent(home)
}

fn client_id() -> String {
  identity.client_id()
}

/// Exchanges the sign-in code, then finds the account's Cloud Code Assist
/// project, provisioning the free tier first when the account has none, as
/// the Antigravity IDE does.
fn exchange(
  code: String,
  redirect: String,
  progress: fn(String) -> Nil,
  endpoints: Endpoints,
) -> Result(Dict(String, Dynamic), String) {
  let app =
    google_oauth.App(
      "Antigravity",
      identity.client_id(),
      identity.client_secret(),
      endpoints.token,
    )
  use tokens <- result.try(google_oauth.exchange(app, code, redirect))
  progress("getting user info")
  let email = google_oauth.email(endpoints.userinfo, tokens.access)
  use project <- result.try(provision.discover(
    provision.Context(
      endpoints.cloud_code,
      tokens.access,
      email,
      identity.sign_in_user_agent(),
    ),
    progress,
  ))
  let fields = [
    #("access", dynamic.string(tokens.access)),
    #("refresh", dynamic.string(tokens.refresh)),
    #("type", dynamic.string("oauth")),
    #("projectId", dynamic.string(project)),
    ..case tokens.expires {
      Some(expires) -> [#("expires", dynamic.int(expires))]
      None -> []
    }
  ]
  let fields = case email {
    "" -> fields
    email -> [#("email", dynamic.string(email)), ..fields]
  }
  Ok(dict.from_list(fields))
}

/// How /login names a stored Google account, with any limit still running.
fn account(credential: Dynamic) -> oauth.Account {
  case decode.run(credential, decode.dict(decode.dynamic, decode.dynamic)) {
    Error(_) -> oauth.account("", "invalid antigravity account", "", False)
    Ok(_) -> {
      let label = case
        decode.run(credential, decode.at(["email"], decode.string))
      {
        Ok("") | Error(_) -> "antigravity account"
        Ok(email) -> email
      }
      oauth.Account(
        ..oauth.account(
          accounts.login_identity(credential),
          label,
          limit_detail(credential, albedo_clock.system_ms()),
          oauth.selected(credential),
        ),
        email: oauth.reported(credential, "email"),
        needs_sign_in: is_suspended(credential),
      )
    }
  }
}

/// "suspended by Google" for a suspended account; else its account-wide
/// `limitedUntil` and each meter still limited, by meter name.
fn limit_detail(credential: Dynamic, now: Int) -> String {
  case is_suspended(credential) {
    True -> "suspended by Google"
    False -> meter_detail(credential, now)
  }
}

/// Whether Google suspended the account: a nonempty `suspended` record.
fn is_suspended(credential: Dynamic) -> Bool {
  let record =
    decode.at(["suspended"], decode.dict(decode.string, decode.dynamic))
    |> decode.map(fn(record) { !dict.is_empty(record) })
  decode.run(credential, record) == Ok(True)
}

fn meter_detail(credential: Dynamic, now: Int) -> String {
  let meters =
    decode.run(
      credential,
      decode.at(["limitedMeters"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.unwrap(dict.new())
  // A mark without a meter limits the whole account, beside any meter's.
  let account = case
    decode.run(credential, decode.at(["limitedUntil"], decode.int))
  {
    Ok(until) if until > now -> ["limited until " <> oauth.local_time(until)]
    _ -> []
  }
  meters
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.filter_map(fn(meter) {
    case decode.run(meter.1, decode.int) {
      Ok(until) if until > now ->
        Ok(
          "limited on "
          <> accounts.meter_title(meter.0)
          <> " until "
          <> oauth.local_time(until),
        )
      _ -> Error(Nil)
    }
  })
  |> list.append(account, _)
  |> string.join(" · ")
}

//// OAuth for streamable HTTP MCP servers, as the MCP authorization spec asks
//// (2025-11-25 and 2026-07-28 basic/authorization): Protected Resource
//// Metadata discovery (RFC 9728), authorization server metadata (RFC 8414 and
//// OpenID Connect discovery, in the spec's order), a configured client or
//// Dynamic Client Registration (RFC 7591), the authorization code flow with
//// PKCE S256 and the resource parameter (RFC 8707), refresh, and step-up on
//// insufficient_scope. The sign-in service (oauth_flows) runs the browser
//// half: its loopback listener, state check and paste race.
////
//// Each server's sign-in lives in creds.json under mcp.<server>.oauth, never
//// in extension settings. Its `state` is needs_sign_in, signed_in or
//// signed_out. Its `resource` is the server URL it belongs to, so a record
//// left by a server of the same name at another URL is never sent anywhere.

import albedo_bytes/term
import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth_protocol.{
  type Object, MetadataInvalid, Refused, Tokens, Unasked,
} as protocol
import albedo_file
import albedo_http/buffered
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/oauth
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const skew_ms = 60_000

const refresh_wait_ms = 30_000

/// Why a step stopped: a reason the user sees, or a value albedo could not
/// use, which each entrypoint reports in its own words.
type Failure {
  Failed(String)
  Broken
}

/// What discovery found for one server, everything a sign-in needs before
/// the browser opens.
pub opaque type Plan {
  Plan(
    home: String,
    name: String,
    url: String,
    resource: String,
    metadata_url: Dynamic,
    issuer: String,
    metadata: Object,
    client: ClientSource,
    scope: Option(String),
  )
}

/// How albedo is known to the authorization server.
type ClientSource {
  Configured(id: String, secret: Dynamic)
  Register(endpoint: String)
}

/// A client albedo authenticates as: its id, its secret or null, and how the
/// token endpoint expects the secret.
type Registered {
  Registered(id: String, secret: Dynamic, method: Dynamic)
}

/// Whether a credential update must confirm `name` is already configured with
/// `url` in `extensions.json`. Live connections require it so a stale client
/// cannot clobber a newer URL's sign-in; `PATCH /settings/mcp` candidate probes
/// skip it because they run before `extensions.json` is written.
type UpdateGuard {
  RequireConfigured
  Candidate
}

// ---- tokens for requests ------------------------------------------------

/// The client.Auth for one configured server's OAuth sign-in in `home`.
pub fn auth(home: String, name: String, url: String) -> client.Auth {
  auth_with(home, name, url, RequireConfigured)
}

/// The client.Auth for an unpublished `PATCH /settings/mcp` candidate probe.
pub fn candidate_auth(home: String, name: String, url: String) -> client.Auth {
  auth_with(home, name, url, Candidate)
}

fn auth_with(
  home: String,
  name: String,
  url: String,
  guard: UpdateGuard,
) -> client.Auth {
  client.Auth(
    fn(refused) { access_with(home, name, url, refused, guard) },
    fn(status, challenge) {
      challenged_with(home, name, url, status, challenge, guard)
    },
  )
}

/// The bearer token for the next request to `url`: None when the server has
/// no sign-in, or Error with the reason when it needs one. `rejected` is the
/// token the server just refused with 401, which is refreshed once unless
/// another request already replaced it. Refreshes of one server are
/// single-flight. A refresh the authorization server refuses marks the server
/// as needing sign-in instead of trying again.
pub fn access(
  home: String,
  name: String,
  url: String,
  rejected: Option(String),
) -> Result(Option(String), String) {
  access_with(home, name, url, rejected, RequireConfigured)
}

fn access_with(
  home: String,
  name: String,
  url: String,
  rejected: Option(String),
  guard: UpdateGuard,
) -> Result(Option(String), String) {
  case record(home, name, url) {
    None -> Ok(None)
    Some(saved) ->
      case usable(saved, rejected) {
        Ok(Some(token)) -> Ok(Some(token))
        Ok(None) -> refreshed(home, name, url, rejected, guard)
        Error(reason) -> Error(reason)
      }
  }
}

/// Ok(Some(token)) for a token worth sending, Ok(None) for one to refresh.
fn usable(
  saved: Object,
  rejected: Option(String),
) -> Result(Option(String), String) {
  case protocol.text(saved, "state"), protocol.text(saved, "access") {
    Some("signed_in"), Some(token) -> {
      let fresh = case protocol.decode_field(saved, "expires", decode.int) {
        Ok(expires) -> expires - albedo_clock.system_ms() > skew_ms
        Error(Nil) -> True
      }
      case fresh, rejected {
        True, None -> Ok(Some(token))
        True, Some(other) if other != token -> Ok(Some(token))
        _, _ -> Ok(None)
      }
    }
    _, _ -> Error(reason(saved))
  }
}

fn refreshed(
  home: String,
  name: String,
  url: String,
  rejected: Option(String),
  guard: UpdateGuard,
) -> Result(Option(String), String) {
  let run = fn() {
    case record(home, name, url) {
      None -> Ok(None)
      Some(saved) ->
        case usable(saved, rejected) {
          Ok(Some(token)) -> Ok(Some(token))
          Error(reason) -> Error(reason)
          Ok(None) -> refresh(home, name, url, saved, rejected, guard)
        }
    }
  }
  case
    albedo_file.with_lock(
      albedo_file.join(home, "mcp-oauth/" <> name),
      albedo_file.Within(refresh_wait_ms),
      run,
    )
  {
    Ok(answer) -> answer
    Error(Nil) -> Error("the sign-in is still refreshing")
  }
}

fn refresh(
  home: String,
  name: String,
  url: String,
  saved: Object,
  rejected: Option(String),
  guard: UpdateGuard,
) -> Result(Option(String), String) {
  case protocol.text(saved, "refresh") {
    Some(refresh_token) ->
      refresh_with_token(home, name, url, saved, rejected, refresh_token, guard)
    None -> {
      let reason = "the sign-in expired; sign in again"
      use _ <- result.try(
        update_with(home, name, url, guard, fn(current) {
          needs_sign_in(current, reason)
        }),
      )
      Error(reason)
    }
  }
}

fn refresh_with_token(
  home: String,
  name: String,
  url: String,
  saved: Object,
  rejected: Option(String),
  refresh_token: String,
  guard: UpdateGuard,
) -> Result(Option(String), String) {
  let resource =
    dict.get(saved, "resourceParameter")
    |> result.unwrap(dynamic.string(url))
  use resource <- result.try(
    decode.run(resource, decode.string)
    |> result.replace_error("MCP OAuth resourceParameter must be a string"),
  )
  let form = [
    #("grant_type", "refresh_token"),
    #("refresh_token", refresh_token),
    #("resource", resource),
  ]
  case protocol.token_request(saved, form) {
    Tokens(tokens) -> {
      let next =
        protocol.with_tokens(saved, tokens, protocol.field(saved, "scope"))
      use _ <- result.try(update_with(home, name, url, guard, fn(_) { next }))
      Ok(protocol.text(next, "access"))
    }
    Refused(_) -> {
      let reason = "the saved sign-in expired; sign in again"
      use _ <- result.try(
        update_with(home, name, url, guard, fn(current) {
          needs_sign_in(current, reason)
        }),
      )
      Error(reason)
    }
    Unasked(reason) ->
      // The authorization server could not be asked: a token that has
      // not been refused yet is still worth sending.
      case rejected, protocol.text(saved, "access") {
        None, Some(token) -> Ok(Some(token))
        _, _ -> Error("could not refresh the sign-in: " <> reason)
      }
    // No refresh can succeed, so the expired token is not sent.
    MetadataInvalid(reason) -> Error(reason)
  }
}

/// Records what a 401 or 403 from the server says and returns the reason the
/// request cannot go on. A 401 to a server without a sign-in, or one whose
/// token was refused even after a refresh, needs sign-in. A 403
/// insufficient_scope keeps the token and asks for the wider scope, the
/// union of what was asked before and what the challenge names (2026-07-28
/// basic/authorization, "Step-Up Authorization Flow").
fn challenged_with(
  home: String,
  name: String,
  url: String,
  status: Int,
  header: String,
  guard: UpdateGuard,
) -> String {
  let challenge = protocol.parse_challenge(header)
  let metadata = dict.get(challenge, "resource_metadata") |> option.from_result
  let scope = dict.get(challenge, "scope") |> option.from_result
  case status, dict.get(challenge, "error") {
    403, Ok("insufficient_scope") -> {
      let wider =
        protocol.union(
          option.then(record(home, name, url), protocol.requested),
          scope,
        )
      let reason =
        "the server needs wider access ("
        <> wider
        <> "); sign in again to grant it"
      let saved =
        update_with(home, name, url, guard, fn(current) {
          current
          |> dict.insert("stepUp", dynamic.string(wider))
          |> dict.insert("reason", dynamic.string(reason))
          |> with_challenge(metadata, None)
        })
      case saved {
        Ok(_) -> reason
        Error(error) -> error
      }
    }
    _, _ -> {
      let reason = case
        option.then(record(home, name, url), protocol.text(_, "state"))
      {
        Some("signed_in") ->
          "the server refused the saved sign-in; sign in again"
        Some("signed_out") -> "signed out"
        _ -> "the server asks you to sign in"
      }
      let saved =
        update_with(home, name, url, guard, fn(current) {
          needs_sign_in(current, reason) |> with_challenge(metadata, scope)
        })
      case saved {
        Ok(_) -> reason
        Error(error) -> error
      }
    }
  }
}

fn with_challenge(
  saved: Object,
  metadata: Option(String),
  scope: Option(String),
) -> Object {
  let keep = fn(saved, key, value) {
    case value {
      Some(value) -> dict.insert(saved, key, dynamic.string(value))
      None -> saved
    }
  }
  saved
  |> keep("resourceMetadata", metadata)
  |> keep("challengeScope", scope)
}

fn needs_sign_in(saved: Object, reason: String) -> Object {
  saved
  |> dict.drop(["access", "refresh", "expires"])
  |> dict.insert("state", dynamic.string("needs_sign_in"))
  |> dict.insert("reason", dynamic.string(reason))
}

/// A record whose tokens are dropped by the user. What the server asked for
/// and the client it registered stay for the next sign-in.
pub fn signed_out(saved: Dynamic) -> Dynamic {
  let saved = case decode.run(saved, protocol.object_decoder()) {
    Ok(saved) ->
      dict.drop(saved, ["access", "refresh", "expires", "reason", "label"])
    Error(_) -> dict.new()
  }
  saved
  |> dict.insert("state", dynamic.string("signed_out"))
  |> protocol.to_dynamic
}

fn reason(saved: Object) -> String {
  case protocol.text(saved, "state"), protocol.text(saved, "reason") {
    Some("signed_out"), _ -> "signed out"
    _, Some(reason) -> reason
    _, None -> "the server asks you to sign in"
  }
}

// ---- sign-in ------------------------------------------------------------

/// Everything a sign-in needs before the browser opens: the server's
/// protected resource metadata, its authorization server's metadata, the
/// scope to ask for and how albedo is known to that server.
pub fn discover(home: String, name: String) -> Result(Plan, String) {
  answer("could not prepare the sign-in", fn() {
    use url <- result.try(server_url(home, name))
    let saved = record(home, name, url) |> option.unwrap(dict.new())
    let named = protocol.field(saved, "resourceMetadata")
    use resource <- result.try(protected_resource(url, named))
    use parameter <- result.try(resource_parameter(
      url,
      protocol.field(resource, "resource"),
    ))
    use issuer <- result.try(
      case
        protocol.decode_field(
          resource,
          "authorization_servers",
          decode.list(decode.dynamic),
        )
      {
        Ok([first, ..]) ->
          decode.run(first, decode.string)
          |> result.replace_error(Failed(
            "the server names no authorization server",
          ))
        _ -> Error(Failed("the server names no authorization server"))
      },
    )
    use _ <- result.try(allowed_endpoint(url, issuer))
    use metadata <- result.try(authorization_server(url, issuer))
    use _ <- result.try(
      case
        protocol.decode_field(
          metadata,
          "code_challenge_methods_supported",
          decode.list(decode.dynamic),
        )
      {
        Ok(methods) ->
          case list.contains(methods, dynamic.string("S256")) {
            True -> Ok(Nil)
            False -> Error(no_pkce)
          }
        Error(Nil) -> Error(no_pkce)
      },
    )
    use source <- result.try(client_source(home, name, metadata))
    use scope <- result.try(scope(saved, resource, metadata))
    Ok(Plan(
      home:,
      name:,
      url:,
      resource: parameter,
      metadata_url: named,
      issuer:,
      metadata:,
      client: source,
      scope:,
    ))
  })
}

const no_pkce =
  Failed("the authorization server does not support PKCE with S256")

fn server_url(home: String, name: String) -> Result(String, Failure) {
  use mcp <- result.try(
    settings.read_extension_section(home, "mcp")
    |> result.replace_error(Broken),
  )
  use servers <- result.try(case dict.get(mcp, "servers") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, protocol.object_decoder())
      |> result.replace_error(Broken)
  })
  case dict.get(servers, name) {
    Error(Nil) -> Error(Failed("no MCP server is named " <> name))
    Ok(server) ->
      case server == term.json_null() {
        True -> Error(Failed("no MCP server is named " <> name))
        False ->
          case decode.run(server, http_server_decoder()) {
            Ok(#(url, True)) -> Ok(url)
            Ok(#(_, False)) ->
              Error(Failed("OAuth sign-in is disabled for this server"))
            Error(_) -> Error(Failed("only HTTP MCP servers sign in"))
          }
      }
  }
}

fn http_server_decoder() -> decode.Decoder(#(String, Bool)) {
  use kind <- decode.field("type", decode.string)
  use url <- decode.field("url", decode.string)
  use oauth <- decode.optional_field("oauth", True, decode.bool)
  case kind {
    "http" -> decode.success(#(url, oauth))
    _ -> decode.failure(#(url, oauth), "HTTP server")
  }
}

/// The resource metadata the 401 named, else the well-known locations in the
/// spec's order: under the endpoint's path, then at the root.
fn protected_resource(url: String, named: Dynamic) -> Result(Object, Failure) {
  use parsed <- result.try(
    protocol.located(url) |> result.replace_error(Broken),
  )
  let #(origin, path, _) = parsed
  let root = origin <> "/.well-known/oauth-protected-resource"
  let well_known = case path {
    "" -> [root]
    _ -> [root <> path, root]
  }
  use candidates <- result.try(case decode.run(named, decode.string) {
    Ok(value) -> allowed_endpoint(url, value) |> result.replace([value])
    Error(_) -> Ok(well_known)
  })
  first_document(
    candidates,
    fn(document) {
      result.is_ok(protocol.decode_field(
        document,
        "authorization_servers",
        decode.list(decode.dynamic),
      ))
    },
    "the server publishes no protected resource metadata",
  )
}

/// The resource parameter: the metadata's `resource` when the server URL is
/// it or lies under it (RFC 9728 section 3.3), else the server URL.
fn resource_parameter(
  url: String,
  resource: Dynamic,
) -> Result(String, Failure) {
  case resource == term.json_null(), decode.run(resource, decode.string) {
    True, _ -> protocol.canonical(url) |> result.replace_error(Broken)
    _, Ok(resource) -> {
      use canonical_resource <- result.try(
        protocol.canonical(resource) |> result.replace_error(Broken),
      )
      use server <- result.try(
        protocol.canonical(url) |> result.replace_error(Broken),
      )
      case protocol.within(server, canonical_resource) {
        True -> Ok(canonical_resource)
        False -> Error(Failed("the server's metadata names another resource"))
      }
    }
    _, Error(_) ->
      Error(Failed("the server's metadata names no valid resource"))
  }
}

/// RFC 8414 metadata, then OpenID Connect discovery, as the spec orders them
/// for an issuer with and without a path. A document whose `issuer` is not
/// the one asked for is not used.
fn authorization_server(
  url: String,
  issuer: String,
) -> Result(Object, Failure) {
  use #(origin, path, _) <- result.try(
    protocol.located(issuer) |> result.replace_error(Broken),
  )
  let candidates = case path {
    "" -> [
      origin <> "/.well-known/oauth-authorization-server",
      origin <> "/.well-known/openid-configuration",
    ]
    _ -> [
      origin <> "/.well-known/oauth-authorization-server" <> path,
      origin <> "/.well-known/openid-configuration" <> path,
      origin <> path <> "/.well-known/openid-configuration",
    ]
  }
  use metadata <- result.try(first_document(
    candidates,
    fn(document) {
      protocol.field(document, "issuer") == dynamic.string(issuer)
    },
    "the authorization server publishes no metadata for its issuer",
  ))
  use _ <- result.try(
    list.try_each(
      ["authorization_endpoint", "token_endpoint", "registration_endpoint"],
      fn(key) {
        let value = protocol.field(metadata, key)
        case decode.run(value, decode.string) {
          Ok(endpoint) -> allowed_endpoint(url, endpoint)
          Error(_) ->
            case key == "registration_endpoint" && value == term.json_null() {
              True -> Ok(Nil)
              False ->
                Error(Failed("the authorization server metadata has no " <> key))
            }
        }
      },
    ),
  )
  Ok(metadata)
}

fn first_document(
  candidates: List(String),
  valid: fn(Object) -> Bool,
  reason: String,
) -> Result(Object, Failure) {
  case candidates {
    [] -> Error(Failed(reason))
    [candidate, ..rest] -> {
      let document = case protocol.fetch_json("get", candidate, [], None) {
        Ok(#(200, Some(document))) ->
          decode.run(document, protocol.object_decoder()) |> option.from_result
        _ -> None
      }
      case document {
        Some(document) ->
          case valid(document) {
            True -> Ok(document)
            False -> first_document(rest, valid, reason)
          }
        None -> first_document(rest, valid, reason)
      }
    }
  }
}

/// Authorization server endpoints must use https (2025-11-25
/// basic/authorization, "Communication Security"). A server the user reaches
/// over plain http on a network they trust may name plain http ones too.
fn allowed_endpoint(url: String, endpoint: String) -> Result(Nil, Failure) {
  use <- bool.guard(
    when: !url_allowed(endpoint),
    return: Error(Failed("the authorization server named an invalid URL")),
  )
  use <- bool.guard(
    when: string.starts_with(endpoint, "https://")
      || string.starts_with(url, "http://"),
    return: Ok(Nil),
  )
  Error(Failed("the authorization server must use https"))
}

/// Whether `url` is an http or https URL with a host, and with neither user
/// information nor a fragment.
pub fn url_allowed(url: String) -> Bool {
  protocol.url_allowed(url)
}

/// The scope to ask for: a pending step-up, else the 401's scope, else the
/// resource's scopes_supported (2026-07-28 basic/authorization, "Scope
/// Selection Strategy"), with offline_access when the authorization server
/// lists it, so a refresh token may come back.
fn scope(
  saved: Object,
  resource: Object,
  metadata: Object,
) -> Result(Option(String), Failure) {
  use base <- result.try(case protocol.requested(saved) {
    Some(scope) -> Ok(Some(scope))
    None ->
      case
        protocol.decode_field(
          resource,
          "scopes_supported",
          decode.list(decode.dynamic),
        )
      {
        Ok([_, ..] as scopes) ->
          list.try_map(scopes, fn(scope) { decode.run(scope, decode.string) })
          |> result.map(fn(scopes) { Some(string.join(scopes, " ")) })
          |> result.replace_error(Broken)
        _ -> Ok(None)
      }
  })
  let offline =
    protocol.decode_field(
      metadata,
      "scopes_supported",
      decode.list(decode.dynamic),
    )
    |> result.unwrap([])
    |> list.contains(dynamic.string("offline_access"))
  Ok(case base, offline {
    None, True -> Some("offline_access")
    None, False -> None
    Some(base), True -> Some(protocol.union(Some(base), Some("offline_access")))
    Some(base), False -> Some(base)
  })
}

/// How albedo is known to the authorization server, in the spec's order
/// (2026-07-28 basic/authorization/client-registration): a client the user
/// configured for this server, then Dynamic Client Registration. Client ID
/// Metadata Documents come between them in the spec, but they need an https
/// URL albedo can host the document at, and a local daemon has none.
fn client_source(
  home: String,
  name: String,
  metadata: Object,
) -> Result(ClientSource, Failure) {
  case configured_client(home, name) {
    Some(source) -> Ok(source)
    None ->
      case
        protocol.decode_field(metadata, "registration_endpoint", decode.string)
      {
        Ok(endpoint) -> Ok(Register(endpoint))
        Error(Nil) ->
          Error(Failed(
            "the authorization server offers no client registration; configure a client id for this server",
          ))
      }
  }
}

fn configured_client(home: String, name: String) -> Option(ClientSource) {
  let configured = {
    use servers <- result.try(
      credentials.mcp_secrets(home) |> result.replace_error(Nil),
    )
    use secrets <- result.try(dict.get(servers, name))
    use configured <- result.try(
      decode.run(secrets, decode.at(["oauthClient"], protocol.object_decoder()))
      |> result.replace_error(Nil),
    )
    case protocol.text(configured, "clientId") {
      Some(id) if id != "" ->
        Ok(Configured(
          id,
          dict.get(configured, "clientSecret")
            |> result.unwrap(term.json_null()),
        ))
      _ -> Error(Nil)
    }
  }
  option.from_result(configured)
}

/// The authorize URL for one grant, registering albedo first when the
/// authorization server has no client for this redirect yet.
pub fn authorize(plan: Plan, grant: oauth.Grant) -> Result(String, String) {
  answer("could not start the sign-in", fn() {
    use registered <- result.try(registered(plan, grant.redirect))
    let query =
      list.append(
        [
          #("response_type", "code"),
          #("client_id", registered.id),
          #("redirect_uri", grant.redirect),
          #("code_challenge", grant.challenge),
          #("code_challenge_method", "S256"),
          #("state", grant.state),
          #("resource", plan.resource),
        ],
        case plan.scope {
          Some(scope) -> [#("scope", scope)]
          None -> []
        },
      )
    use endpoint <- result.try(
      protocol.decode_field(
        plan.metadata,
        "authorization_endpoint",
        decode.string,
      )
      |> result.replace_error(Broken),
    )
    let separator = case string.contains(endpoint, "?") {
      True -> "&"
      False -> "?"
    }
    Ok(endpoint <> separator <> oauth.form_query(query))
  })
}

/// The configured client, a registration this authorization server issued
/// for `redirect`, or a new one (RFC 7591), kept per issuer so another
/// authorization server never sees it.
fn registered(plan: Plan, redirect: String) -> Result(Registered, Failure) {
  case plan.client {
    Configured(id, secret) ->
      Ok(Registered(
        id,
        secret,
        dynamic.string(case secret == term.json_null() {
          True -> "none"
          False -> "client_secret_basic"
        }),
      ))
    Register(endpoint) -> {
      let saved =
        record(plan.home, plan.name, plan.url)
        |> option.then(fn(saved) {
          decode.run(
            saved |> protocol.to_dynamic,
            decode.at(["registration"], protocol.object_decoder()),
          )
          |> option.from_result
        })
        |> option.then(fn(registration) {
          case
            protocol.field(registration, "issuer")
            == dynamic.string(plan.issuer)
            && protocol.field(registration, "redirectUri")
            == dynamic.string(redirect)
          {
            True -> Some(registration)
            False -> None
          }
        })
      case saved {
        Some(registration) ->
          case protocol.text(registration, "clientId") {
            Some(id) ->
              Ok(Registered(
                id,
                dict.get(registration, "clientSecret")
                  |> result.unwrap(term.json_null()),
                dict.get(registration, "authMethod")
                  |> result.unwrap(dynamic.string("none")),
              ))
            None -> Error(Broken)
          }
        None -> register(plan, endpoint, redirect)
      }
    }
  }
}

fn register(
  plan: Plan,
  endpoint: String,
  redirect: String,
) -> Result(Registered, Failure) {
  let request = [
    #("client_name", dynamic.string("albedo")),
    #("redirect_uris", dynamic.list([dynamic.string(redirect)])),
    #(
      "grant_types",
      dynamic.list([
        dynamic.string("authorization_code"),
        dynamic.string("refresh_token"),
      ]),
    ),
    #("response_types", dynamic.list([dynamic.string("code")])),
    #("token_endpoint_auth_method", dynamic.string("none")),
    #("application_type", dynamic.string("native")),
  ]
  let request = case plan.scope {
    Some(scope) -> [#("scope", dynamic.string(scope)), ..request]
    None -> request
  }
  let body =
    request |> dict.from_list |> protocol.to_dynamic |> protocol.encode_json
  case
    protocol.fetch_json(
      "post",
      endpoint,
      [],
      Some(buffered.Body("application/json", bit_array.from_string(body))),
    )
  {
    Ok(#(status, Some(answer))) if status == 200 || status == 201 ->
      case decode.run(answer, protocol.object_decoder()) {
        Ok(answer) -> save_registration(plan, redirect, answer, status)
        Error(_) ->
          Error(
            Failed(protocol.described(
              "client registration",
              status,
              Some(answer),
            )),
          )
      }
    Ok(#(status, answer)) ->
      Error(Failed(protocol.described("client registration", status, answer)))
    Error(reason) -> Error(Failed(reason))
  }
}

fn save_registration(
  plan: Plan,
  redirect: String,
  answer: Object,
  status: Int,
) -> Result(Registered, Failure) {
  use id <- result.try(
    protocol.text(answer, "client_id")
    |> option.to_result(
      Failed(protocol.described(
        "client registration",
        status,
        Some(protocol.to_dynamic(answer)),
      )),
    ),
  )
  let secret = case protocol.text(answer, "client_secret") {
    Some(secret) -> dynamic.string(secret)
    None -> term.json_null()
  }
  let method = case protocol.text(answer, "token_endpoint_auth_method") {
    Some(method) -> method
    None ->
      case secret == term.json_null() {
        True -> "none"
        False -> "client_secret_basic"
      }
  }
  let registration =
    dict.from_list([
      #("issuer", dynamic.string(plan.issuer)),
      #("redirectUri", dynamic.string(redirect)),
      #("clientId", dynamic.string(id)),
      #("clientSecret", secret),
      #("authMethod", dynamic.string(method)),
    ])
  use _ <- result.try(
    update(plan.home, plan.name, plan.url, fn(current) {
      dict.insert(current, "registration", protocol.to_dynamic(registration))
    })
    |> result.map_error(Failed),
  )
  Ok(Registered(id, secret, dynamic.string(method)))
}

/// Trades the authorization code for tokens and returns the credential the
/// sign-in stores. An `iss` in the response must be the issuer albedo asked
/// (RFC 9207 section 2.4), and one the server promised must be there.
pub fn exchange(
  plan: Plan,
  grant: oauth.Grant,
  code: String,
  iss: Option(String),
) -> Result(Dict(String, Dynamic), String) {
  answer("could not finish the sign-in", fn() {
    let promised =
      protocol.field(
        plan.metadata,
        "authorization_response_iss_parameter_supported",
      )
      == dynamic.bool(True)
    use _ <- result.try(case iss, promised {
      Some(issuer), _ if issuer == plan.issuer -> Ok(Nil)
      Some(_), _ ->
        Error(Failed("the authorization response came from another issuer"))
      None, True ->
        Error(Failed("the authorization response did not name its issuer"))
      None, False -> Ok(Nil)
    })
    use registered <- result.try(registered(plan, grant.redirect))
    let client =
      dict.from_list([
        #("tokenEndpoint", protocol.field(plan.metadata, "token_endpoint")),
        #("clientId", dynamic.string(registered.id)),
        #("clientSecret", registered.secret),
        #("authMethod", registered.method),
      ])
    let form = [
      #("grant_type", "authorization_code"),
      #("code", code),
      #("redirect_uri", grant.redirect),
      #("code_verifier", grant.verifier),
      #("resource", plan.resource),
    ]
    case protocol.token_request(client, form) {
      Tokens(tokens) -> {
        let base =
          client
          |> dict.insert("issuer", dynamic.string(plan.issuer))
          |> dict.insert("resource", dynamic.string(plan.url))
          |> dict.insert("resourceParameter", dynamic.string(plan.resource))
          |> dict.insert("resourceMetadata", plan.metadata_url)
        let requested = case plan.scope {
          Some(scope) -> dynamic.string(scope)
          None -> term.json_null()
        }
        Ok(protocol.with_tokens(base, tokens, requested))
      }
      Refused(reason) -> Error(Failed(reason))
      Unasked(reason) | MetadataInvalid(reason) -> Error(Failed(reason))
    }
  })
}

/// The account a stored credential names: one per server, so a new sign-in
/// replaces the last.
pub fn account(name: String, credential: Dynamic) -> oauth.Account {
  let label =
    decode.run(credential, decode.at(["label"], decode.string))
    |> result.unwrap(name)
  oauth.account("mcp:" <> name, label, "MCP server " <> name, False)
}

/// Creds with this server's signed-in credential in place, keeping the
/// registration an earlier sign-in made. The sign-in service calls it under
/// the settings lock.
pub fn signed_in(
  creds: Dynamic,
  name: String,
  credential: Dynamic,
) -> Result(Dynamic, String) {
  let invalid = "invalid MCP credential store"
  use document <- result.try(
    decode.run(creds, protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  use servers <- result.try(case dict.get(document, "mcp") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, protocol.object_decoder())
      |> result.replace_error(invalid)
  })
  use secrets <- result.try(
    dict.get(servers, name)
    |> result.unwrap(protocol.to_dynamic(dict.new()))
    |> decode.run(protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  let previous =
    dict.get(secrets, "oauth")
    |> result.try(fn(value) {
      decode.run(value, protocol.object_decoder()) |> result.replace_error(Nil)
    })
    |> result.unwrap(dict.new())
  use credential <- result.try(
    decode.run(credential, protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  let kept = dict.take(previous, ["registration", "challengeScope"])
  let secrets =
    dict.insert(
      secrets,
      "oauth",
      protocol.to_dynamic(dict.merge(kept, credential)),
    )
  let servers = dict.insert(servers, name, protocol.to_dynamic(secrets))
  Ok(
    dict.insert(document, "mcp", protocol.to_dynamic(servers))
    |> protocol.to_dynamic,
  )
}

/// Whether a token response's fields describe a token albedo can send: a
/// bearer token, in any case, or one with no `token_type` at all.
pub fn sendable(tokens: Dict(String, Dynamic)) -> Bool {
  protocol.sendable(tokens)
}

// ---- creds.json ---------------------------------------------------------

/// This server's sign-in record when it belongs to `url`.
fn record(home: String, name: String, url: String) -> Option(Object) {
  {
    use servers <- result.try(
      credentials.mcp_secrets(home) |> result.replace_error(Nil),
    )
    use secrets <- result.try(dict.get(servers, name))
    owned(secrets, url)
  }
  |> option.from_result
}

/// The `oauth` record in one server's secrets when it belongs to `url`.
fn owned(secrets: Dynamic, url: String) -> Result(Object, Nil) {
  use saved <- result.try(
    decode.run(secrets, decode.at(["oauth"], protocol.object_decoder()))
    |> result.replace_error(Nil),
  )
  case protocol.text(saved, "resource") {
    Some(resource) if resource == url -> Ok(saved)
    _ -> Error(Nil)
  }
}

/// Replaces this server's record with `change(current)` under the settings
/// lock. A record for another URL is started afresh.
fn update(
  home: String,
  name: String,
  url: String,
  change: fn(Object) -> Object,
) -> Result(Nil, String) {
  update_with(home, name, url, RequireConfigured, change)
}

fn update_with(
  home: String,
  name: String,
  url: String,
  guard: UpdateGuard,
  change: fn(Object) -> Object,
) -> Result(Nil, String) {
  credentials.update_section(home, "mcp", fn(servers) {
    use _ <- result.try(case guard {
      RequireConfigured -> still_configured(home, name, url)
      Candidate -> Ok(Nil)
    })
    use secrets <- result.map(
      dict.get(servers, name)
      |> result.unwrap(protocol.to_dynamic(dict.new()))
      |> decode.run(protocol.object_decoder())
      |> result.replace_error("invalid settings"),
    )
    let current = case owned(protocol.to_dynamic(secrets), url) {
      Ok(current) -> current
      Error(Nil) ->
        dict.from_list([
          #("resource", dynamic.string(url)),
          #("state", dynamic.string("needs_sign_in")),
        ])
    }
    let next = change(current)
    case next == current {
      True -> servers
      False -> {
        let secrets = dict.insert(secrets, "oauth", protocol.to_dynamic(next))
        dict.insert(servers, name, protocol.to_dynamic(secrets))
      }
    }
  })
}

/// Ok while `name` is still configured with `url`. A connection built for an
/// earlier configuration must not write the sign-in of the current one, so
/// `update` asks this under the settings lock that also guards
/// `extensions.json`.
fn still_configured(
  home: String,
  name: String,
  url: String,
) -> Result(Nil, String) {
  case server_url(home, name) {
    Ok(configured) if configured == url -> Ok(Nil)
    Ok(_) ->
      Error(
        "MCP server configuration changed; reload before updating its sign-in",
      )
    Error(Failed(reason)) -> Error(reason)
    Error(Broken) -> Error("could not read MCP server configuration")
  }
}

// ---- values -------------------------------------------------------------

/// Runs one entrypoint: a failure's reason, or `generic` for a value albedo
/// could not use or a crash.
fn answer(
  generic: String,
  run: fn() -> Result(a, Failure),
) -> Result(a, String) {
  case albedo_protect.attempt(run) {
    Ok(Ok(value)) -> Ok(value)
    Ok(Error(Failed(reason))) -> Error(reason)
    Ok(Error(Broken)) | Error(_) -> Error(generic)
  }
}

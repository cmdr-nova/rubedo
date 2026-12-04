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

import albedo_bytes/scalars
import albedo_bytes/term
import albedo_clock
import albedo_ext_mcp/client
import albedo_file
import albedo_http/buffered
import albedo_model as types
import albedo_protect
import albedo_sdk/credentials
import albedo_sdk/http
import albedo_sdk/oauth
import albedo_sdk/settings
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import gleam/uri

const skew_ms = 60_000

const refresh_wait_ms = 30_000

const fetch_ms = 15_000

const max_body = 1_048_576

/// A sign-in record, a token response, or a metadata document.
type Object =
  Dict(String, Dynamic)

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

type TokenAnswer {
  Tokens(Object)
  /// The authorization server answered with an OAuth error.
  Refused(String)
  /// The authorization server could not be asked.
  Unasked(String)
  /// The saved client metadata names no usable token endpoint or client
  /// ID, so no refresh can ever be asked.
  MetadataInvalid(String)
}

// ---- tokens for requests ------------------------------------------------

/// The client.Auth for one server's OAuth sign-in in `home`.
pub fn auth(home: String, name: String, url: String) -> client.Auth {
  client.Auth(
    fn(refused) { access(home, name, url, refused) },
    fn(status, challenge) { challenged(home, name, url, status, challenge) },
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
  case record(home, name, url) {
    None -> Ok(None)
    Some(saved) ->
      case usable(saved, rejected) {
        Ok(Some(token)) -> Ok(Some(token))
        Ok(None) -> refreshed(home, name, url, rejected)
        Error(reason) -> Error(reason)
      }
  }
}

/// Ok(Some(token)) for a token worth sending, Ok(None) for one to refresh.
fn usable(
  saved: Object,
  rejected: Option(String),
) -> Result(Option(String), String) {
  case text(saved, "state"), text(saved, "access") {
    Some("signed_in"), Some(token) -> {
      let fresh = case decode_field(saved, "expires", decode.int) {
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
) -> Result(Option(String), String) {
  let run = fn() {
    case record(home, name, url) {
      None -> Ok(None)
      Some(saved) ->
        case usable(saved, rejected) {
          Ok(Some(token)) -> Ok(Some(token))
          Error(reason) -> Error(reason)
          Ok(None) -> refresh(home, name, url, saved, rejected)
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
) -> Result(Option(String), String) {
  case text(saved, "refresh") {
    Some(refresh_token) -> {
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
      case token_request(saved, form) {
        Tokens(tokens) -> {
          let next = with_tokens(saved, tokens, field(saved, "scope"))
          use _ <- result.try(update(home, name, url, fn(_) { next }))
          Ok(text(next, "access"))
        }
        Refused(_) -> {
          let reason = "the saved sign-in expired; sign in again"
          use _ <- result.try(
            update(home, name, url, fn(current) {
              needs_sign_in(current, reason)
            }),
          )
          Error(reason)
        }
        Unasked(reason) ->
          // The authorization server could not be asked: a token that has
          // not been refused yet is still worth sending.
          case rejected, text(saved, "access") {
            None, Some(token) -> Ok(Some(token))
            _, _ -> Error("could not refresh the sign-in: " <> reason)
          }
        // No refresh can succeed, so the expired token is not sent.
        MetadataInvalid(reason) -> Error(reason)
      }
    }
    None -> {
      let reason = "the sign-in expired; sign in again"
      use _ <- result.try(
        update(home, name, url, fn(current) { needs_sign_in(current, reason) }),
      )
      Error(reason)
    }
  }
}

/// Records what a 401 or 403 from the server says and returns the reason the
/// request cannot go on. A 401 to a server without a sign-in, or one whose
/// token was refused even after a refresh, needs sign-in. A 403
/// insufficient_scope keeps the token and asks for the wider scope, the
/// union of what was asked before and what the challenge names (2026-07-28
/// basic/authorization, "Step-Up Authorization Flow").
pub fn challenged(
  home: String,
  name: String,
  url: String,
  status: Int,
  header: String,
) -> String {
  let challenge = parse_challenge(header)
  let metadata = dict.get(challenge, "resource_metadata") |> option.from_result
  let scope = dict.get(challenge, "scope") |> option.from_result
  case status, dict.get(challenge, "error") {
    403, Ok("insufficient_scope") -> {
      let wider = union(option.then(record(home, name, url), requested), scope)
      let reason =
        "the server needs wider access ("
        <> wider
        <> "); sign in again to grant it"
      let saved =
        update(home, name, url, fn(current) {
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
      let reason = case option.then(record(home, name, url), text(_, "state")) {
        Some("signed_in") ->
          "the server refused the saved sign-in; sign in again"
        Some("signed_out") -> "signed out"
        _ -> "the server asks you to sign in"
      }
      let saved =
        update(home, name, url, fn(current) {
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
  let saved = case decode.run(saved, object_decoder()) {
    Ok(saved) ->
      dict.drop(saved, ["access", "refresh", "expires", "reason", "label"])
    Error(_) -> dict.new()
  }
  saved
  |> dict.insert("state", dynamic.string("signed_out"))
  |> to_dynamic
}

fn reason(saved: Object) -> String {
  case text(saved, "state"), text(saved, "reason") {
    Some("signed_out"), _ -> "signed out"
    _, Some(reason) -> reason
    _, None -> "the server asks you to sign in"
  }
}

/// The scope the last sign-in asked for or a challenge named.
fn requested(saved: Object) -> Option(String) {
  ["stepUp", "scope", "challengeScope"]
  |> list.find_map(fn(key) { text(saved, key) |> option.to_result(Nil) })
  |> option.from_result
}

/// The words of `first` then those of `second` it lacks.
fn union(first: Option(String), second: Option(String)) -> String {
  case first, second {
    None, None -> ""
    Some(first), None -> first
    None, Some(second) -> second
    Some(first), Some(second) -> {
      let words = lexemes(first)
      list.append(
        words,
        list.filter(lexemes(second), fn(word) { !list.contains(words, word) }),
      )
      |> string.join(" ")
    }
  }
}

fn lexemes(value: String) -> List(String) {
  string.split(value, " ") |> list.filter(fn(word) { word != "" })
}

/// The `Bearer` parameters of a WWW-Authenticate value (RFC 6750 section 3,
/// RFC 9728 section 5.1), lower-cased names to unquoted values.
fn parse_challenge(header: String) -> Dict(String, String) {
  let bearer = case
    regexp.compile(
      "\\bbearer\\b(.*)",
      regexp.Options(case_insensitive: True, multi_line: False),
    )
  {
    Ok(re) ->
      case regexp.scan(re, header) {
        [regexp.Match(submatches: [Some(rest), ..], ..), ..] -> rest
        _ -> ""
      }
    Error(_) -> ""
  }
  case
    regexp.from_string(
      "([A-Za-z_]+)\\s*=\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([^,\\s]*))",
    )
  {
    Ok(re) ->
      list.fold(regexp.scan(re, bearer), dict.new(), fn(found, match) {
        case match.submatches {
          [Some(key), Some(quoted), ..] ->
            dict.insert(found, string.lowercase(key), unescape(quoted, ""))
          [Some(key), None, Some(token), ..] ->
            dict.insert(found, string.lowercase(key), token)
          [Some(key), ..] -> dict.insert(found, string.lowercase(key), "")
          _ -> found
        }
      })
    Error(_) -> dict.new()
  }
}

/// Each backslash-escaped character as itself.
fn unescape(rest: String, done: String) -> String {
  case string.split_once(rest, "\\") {
    Error(Nil) -> done <> rest
    Ok(#(before, after)) ->
      case string.pop_grapheme(after) {
        Ok(#(escaped, after)) -> unescape(after, done <> before <> escaped)
        Error(Nil) -> done <> before <> "\\"
      }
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
    let named = field(saved, "resourceMetadata")
    use resource <- result.try(protected_resource(url, named))
    use parameter <- result.try(resource_parameter(
      url,
      field(resource, "resource"),
    ))
    use issuer <- result.try(
      case
        decode_field(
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
        decode_field(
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
      decode.run(value, object_decoder()) |> result.replace_error(Broken)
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
  use parsed <- result.try(located(url))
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
      result.is_ok(decode_field(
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
    True, _ -> canonical(url)
    _, Ok(resource) -> {
      use canonical_resource <- result.try(canonical(resource))
      use server <- result.try(canonical(url))
      case
        server == canonical_resource
        || string.starts_with(server, canonical_resource <> "/")
      {
        True -> Ok(canonical_resource)
        False -> Error(Failed("the server's metadata names another resource"))
      }
    }
    _, Error(_) ->
      Error(Failed("the server's metadata names no valid resource"))
  }
}

fn canonical(url: String) -> Result(String, Failure) {
  case uri.parse(url) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      port: port,
      path: path,
      query: query,
      ..,
    )) -> {
      let query = case query {
        Some(query) -> "?" <> query
        None -> ""
      }
      Ok(
        origin(string.lowercase(scheme), string.lowercase(host), port)
        <> trim_slashes(path)
        <> query,
      )
    }
    _ -> Error(Broken)
  }
}

/// A URL's origin, its path without trailing slashes, and the parsed URL.
fn located(url: String) -> Result(#(String, String, uri.Uri), Failure) {
  case uri.parse(url) {
    Ok(
      uri.Uri(scheme: Some(scheme), host: Some(host), port: port, path:, ..) as parsed,
    ) -> Ok(#(origin(scheme, host, port), trim_slashes(path), parsed))
    _ -> Error(Broken)
  }
}

fn trim_slashes(path: String) -> String {
  let bytes = bit_array.from_string(path)
  let size = bit_array.byte_size(bytes)
  case bit_array.slice(bytes, size - 1, 1) {
    Ok(<<"/">>) ->
      bit_array.slice(bytes, 0, size - 1)
      |> result.try(bit_array.to_string)
      |> result.unwrap("")
      |> trim_slashes
    _ -> path
  }
}

fn origin(scheme: String, host: String, port: Option(Int)) -> String {
  let host = case string.contains(host, ":") {
    True -> "[" <> host <> "]"
    False -> host
  }
  case port {
    None -> scheme <> "://" <> host
    Some(port) -> scheme <> "://" <> host <> ":" <> int.to_string(port)
  }
}

/// RFC 8414 metadata, then OpenID Connect discovery, as the spec orders them
/// for an issuer with and without a path. A document whose `issuer` is not
/// the one asked for is not used.
fn authorization_server(
  url: String,
  issuer: String,
) -> Result(Object, Failure) {
  use #(origin, path, _) <- result.try(located(issuer))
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
    fn(document) { field(document, "issuer") == dynamic.string(issuer) },
    "the authorization server publishes no metadata for its issuer",
  ))
  use _ <- result.try(
    list.try_each(
      ["authorization_endpoint", "token_endpoint", "registration_endpoint"],
      fn(key) {
        let value = field(metadata, key)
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
      let document = case fetch_json("get", candidate, [], None) {
        Ok(#(200, Some(document))) ->
          decode.run(document, object_decoder()) |> option.from_result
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
  case url_allowed(endpoint) {
    True ->
      case
        string.starts_with(endpoint, "https://")
        || string.starts_with(url, "http://")
      {
        True -> Ok(Nil)
        False -> Error(Failed("the authorization server must use https"))
      }
    False -> Error(Failed("the authorization server named an invalid URL"))
  }
}

/// Whether `url` is an http or https URL with a host, and with neither user
/// information nor a fragment.
pub fn url_allowed(url: String) -> Bool {
  case uri.parse(url) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      userinfo: None,
      fragment: None,
      ..,
    )) ->
      host != ""
      && {
        scheme == "https"
        && string.starts_with(url, "https:")
        || scheme == "http"
        && string.starts_with(url, "http:")
      }
    _ -> False
  }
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
  use base <- result.try(case requested(saved) {
    Some(scope) -> Ok(Some(scope))
    None ->
      case
        decode_field(resource, "scopes_supported", decode.list(decode.dynamic))
      {
        Ok([_, ..] as scopes) ->
          list.try_map(scopes, fn(scope) { decode.run(scope, decode.string) })
          |> result.map(fn(scopes) { Some(string.join(scopes, " ")) })
          |> result.replace_error(Broken)
        _ -> Ok(None)
      }
  })
  let offline =
    decode_field(metadata, "scopes_supported", decode.list(decode.dynamic))
    |> result.unwrap([])
    |> list.contains(dynamic.string("offline_access"))
  Ok(case base, offline {
    None, True -> Some("offline_access")
    None, False -> None
    Some(base), True -> Some(union(Some(base), Some("offline_access")))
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
      case decode_field(metadata, "registration_endpoint", decode.string) {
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
      decode.run(secrets, decode.at(["oauthClient"], object_decoder()))
      |> result.replace_error(Nil),
    )
    case text(configured, "clientId") {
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
      decode_field(plan.metadata, "authorization_endpoint", decode.string)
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
            saved |> to_dynamic,
            decode.at(["registration"], object_decoder()),
          )
          |> option.from_result
        })
        |> option.then(fn(registration) {
          case
            field(registration, "issuer") == dynamic.string(plan.issuer)
            && field(registration, "redirectUri") == dynamic.string(redirect)
          {
            True -> Some(registration)
            False -> None
          }
        })
      case saved {
        Some(registration) ->
          case text(registration, "clientId") {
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
  let body = request |> dict.from_list |> to_dynamic |> encode_json
  case
    fetch_json(
      "post",
      endpoint,
      [],
      Some(buffered.Body("application/json", bit_array.from_string(body))),
    )
  {
    Ok(#(status, Some(answer))) if status == 200 || status == 201 ->
      case decode.run(answer, object_decoder()) {
        Ok(answer) ->
          case text(answer, "client_id") {
            Some(id) -> {
              let secret = case text(answer, "client_secret") {
                Some(secret) -> dynamic.string(secret)
                None -> term.json_null()
              }
              let method = case text(answer, "token_endpoint_auth_method") {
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
                  dict.insert(current, "registration", to_dynamic(registration))
                })
                |> result.map_error(Failed),
              )
              Ok(Registered(id, secret, dynamic.string(method)))
            }
            None ->
              Error(
                Failed(described(
                  "client registration",
                  status,
                  Some(to_dynamic(answer)),
                )),
              )
          }
        Error(_) ->
          Error(Failed(described("client registration", status, Some(answer))))
      }
    Ok(#(status, answer)) ->
      Error(Failed(described("client registration", status, answer)))
    Error(reason) -> Error(Failed(reason))
  }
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
      field(plan.metadata, "authorization_response_iss_parameter_supported")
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
        #("tokenEndpoint", field(plan.metadata, "token_endpoint")),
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
    case token_request(client, form) {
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
        Ok(with_tokens(base, tokens, requested))
      }
      Refused(reason) -> Error(Failed(reason))
      Unasked(reason) | MetadataInvalid(reason) -> Error(Failed(reason))
    }
  })
}

/// A credential with the token response folded in: the access token, a new
/// refresh token or the old one, when it expires, the granted scope, and the
/// account a token names, for "signed in as".
fn with_tokens(saved: Object, tokens: Object, requested: Dynamic) -> Object {
  let expires = case decode_field(tokens, "expires_in", decode.int) {
    Ok(seconds) if seconds > 0 ->
      dynamic.int(albedo_clock.system_ms() + seconds * 1000)
    _ -> term.json_null()
  }
  let refresh = case text(tokens, "refresh_token") {
    Some(refresh) -> dynamic.string(refresh)
    None -> field(saved, "refresh")
  }
  let granted = case text(tokens, "scope") {
    Some(scope) -> dynamic.string(scope)
    None -> requested
  }
  let label =
    account_label(
      tokens,
      field(saved, "label"),
      dict.get(saved, "issuer") |> result.unwrap(dynamic.string("")),
    )
  saved
  |> dict.insert("state", dynamic.string("signed_in"))
  |> dict.insert("access", field(tokens, "access_token"))
  |> dict.insert("refresh", refresh)
  |> dict.insert("expires", expires)
  |> dict.insert("scope", granted)
  |> dict.insert("label", label)
  |> dict.drop(["reason", "stepUp"])
}

fn account_label(
  tokens: Object,
  previous: Dynamic,
  issuer: Dynamic,
) -> Dynamic {
  let named =
    ["id_token", "access_token"]
    |> list.filter_map(fn(key) {
      text(tokens, key) |> option.to_result(Nil) |> result.try(jwt_claims)
    })
    |> list.flat_map(fn(claims) {
      list.filter_map(["email", "preferred_username", "name", "sub"], fn(key) {
        case text(claims, key) {
          Some(value) if value != "" -> Ok(value)
          _ -> Error(Nil)
        }
      })
    })
  case named, decode.run(previous, decode.string) {
    [name, ..], _ -> dynamic.string(scalars.take(name, 256))
    [], Ok(_) -> previous
    [], Error(_) ->
      case decode.run(issuer, decode.string) {
        Ok(issuer_url) ->
          case uri.parse(issuer_url) {
            Ok(uri.Uri(host: Some(host), ..)) -> dynamic.string(host)
            _ -> issuer
          }
        Error(_) -> issuer
      }
  }
}

fn jwt_claims(token: String) -> Result(Object, Nil) {
  case string.split(token, ".") {
    [_, payload, _] -> {
      use bytes <- result.try(bit_array.base64_url_decode(payload))
      json.parse_bits(bytes, object_decoder()) |> result.replace_error(Nil)
    }
    _ -> Error(Nil)
  }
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
    decode.run(creds, object_decoder()) |> result.replace_error(invalid),
  )
  use servers <- result.try(case dict.get(document, "mcp") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, object_decoder()) |> result.replace_error(invalid)
  })
  use secrets <- result.try(
    dict.get(servers, name)
    |> result.unwrap(to_dynamic(dict.new()))
    |> decode.run(object_decoder())
    |> result.replace_error(invalid),
  )
  let previous =
    dict.get(secrets, "oauth")
    |> result.try(fn(value) {
      decode.run(value, object_decoder()) |> result.replace_error(Nil)
    })
    |> result.unwrap(dict.new())
  use credential <- result.try(
    decode.run(credential, object_decoder()) |> result.replace_error(invalid),
  )
  let kept = dict.take(previous, ["registration", "challengeScope"])
  let secrets =
    dict.insert(secrets, "oauth", to_dynamic(dict.merge(kept, credential)))
  let servers = dict.insert(servers, name, to_dynamic(secrets))
  Ok(dict.insert(document, "mcp", to_dynamic(servers)) |> to_dynamic)
}

// ---- token endpoint -----------------------------------------------------

fn token_request(client: Object, form: List(#(String, String))) -> TokenAnswer {
  case client_metadata(client) {
    Ok(#(endpoint, id)) -> {
      let method =
        dict.get(client, "authMethod") |> result.unwrap(dynamic.string("none"))
      let secret = text(client, "clientSecret")
      let #(form, headers) = case decode.run(method, decode.string), secret {
        Ok("client_secret_basic"), Some(secret) -> {
          let basic =
            bit_array.base64_encode(
              bit_array.from_string(
                oauth.form_component(id) <> ":" <> oauth.form_component(secret),
              ),
              True,
            )
          #(form, [#("authorization", "Basic " <> basic)])
        }
        Ok("client_secret_post"), Some(secret) -> #(
          list.append(form, [#("client_id", id), #("client_secret", secret)]),
          [],
        )
        _, _ -> #(list.append(form, [#("client_id", id)]), [])
      }
      let body =
        buffered.Body(
          "application/x-www-form-urlencoded",
          bit_array.from_string(oauth.form_query(form)),
        )
      case fetch_json("post", endpoint, headers, Some(body)) {
        Ok(#(200, Some(answer))) ->
          case decode.run(answer, object_decoder()) {
            Ok(tokens) ->
              case text(tokens, "access_token") {
                Some(_) ->
                  case sendable(tokens) {
                    True -> Tokens(tokens)
                    False ->
                      Refused(
                        "the authorization server issued a token albedo cannot send",
                      )
                  }
                None ->
                  Unasked(described("the token request", 200, Some(answer)))
              }
            Error(_) ->
              Unasked(described("the token request", 200, Some(answer)))
          }
        Ok(#(status, answer)) if status >= 400 && status < 500 ->
          Refused(described("the token request", status, answer))
        Ok(#(status, answer)) ->
          Unasked(described("the token request", status, answer))
        Error(reason) -> Unasked(reason)
      }
    }
    Error(Nil) -> MetadataInvalid("MCP OAuth client metadata is invalid")
  }
}

/// The token endpoint and client ID a token request uses: an http(s) URL
/// with a host, and a nonempty ID. Anything else can never be asked, so it
/// is refused as invalid metadata rather than as a request that failed.
fn client_metadata(client: Object) -> Result(#(String, String), Nil) {
  use endpoint <- result.try(decode_field(
    client,
    "tokenEndpoint",
    decode.string,
  ))
  use id <- result.try(decode_field(client, "clientId", decode.string))
  case uri.parse(endpoint), id {
    _, "" -> Error(Nil)
    Ok(uri.Uri(scheme: Some(scheme), host: Some(host), ..)), _ if host != "" ->
      case string.lowercase(scheme) {
        "https" | "http" -> Ok(#(endpoint, id))
        _ -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
}

/// Whether a token response's fields describe a token albedo can send: a
/// bearer token, in any case, or one with no `token_type` at all.
pub fn sendable(tokens: Dict(String, Dynamic)) -> Bool {
  token_type(tokens) == Ok("bearer")
}

/// The lowercase token type. Bearer is the default only when the field is
/// absent; a present value that is not a string is an error.
fn token_type(tokens: Object) -> Result(String, Nil) {
  case dict.get(tokens, "token_type") {
    Error(_) -> Ok("bearer")
    Ok(kind) ->
      decode.run(kind, decode.string)
      |> result.map(string.lowercase)
      |> result.replace_error(Nil)
  }
}

fn described(what: String, status: Int, answer: Option(Dynamic)) -> String {
  let error =
    option.to_result(answer, Nil)
    |> result.try(fn(answer) {
      decode.run(answer, object_decoder()) |> result.replace_error(Nil)
    })
  case
    result.try(error, fn(answer) {
      option.to_result(text(answer, "error"), Nil)
    })
  {
    Ok(error_code) -> {
      let detail = case
        result.try(error, fn(answer) {
          option.to_result(text(answer, "error_description"), Nil)
        })
      {
        Ok(detail) -> ": " <> scalars.take(detail, 512)
        Error(Nil) -> ""
      }
      what <> " was refused (" <> error_code <> detail <> ")"
    }
    Error(Nil) -> what <> " failed with HTTP " <> int.to_string(status)
  }
}

/// The status and decoded JSON body of one request, None for a body that is
/// not JSON, or why the server could not be asked.
fn fetch_json(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(buffered.Body),
) -> Result(#(Int, Option(Dynamic)), String) {
  case
    http.request(
      method,
      url,
      [#("accept", "application/json"), ..headers],
      body,
      buffered.Timeouts(fetch_ms, fetch_ms),
    )
  {
    Ok(buffered.Response(status, _, response)) ->
      case bit_array.byte_size(response) <= max_body {
        True ->
          Ok(#(
            status,
            json.parse_bits(response, decode.dynamic) |> option.from_result,
          ))
        False -> Error("the answer was too large")
      }
    Error(_) -> {
      let host = case uri.parse(url) {
        Ok(uri.Uri(host: Some(host), ..)) -> host
        _ -> url
      }
      Error("could not reach " <> host)
    }
  }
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
    decode.run(secrets, decode.at(["oauth"], object_decoder()))
    |> result.replace_error(Nil),
  )
  case text(saved, "resource") {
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
  credentials.update_section(home, "mcp", fn(servers) {
    use secrets <- result.map(
      dict.get(servers, name)
      |> result.unwrap(to_dynamic(dict.new()))
      |> decode.run(object_decoder())
      |> result.replace_error("invalid settings"),
    )
    let current = case owned(to_dynamic(secrets), url) {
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
        let secrets = dict.insert(secrets, "oauth", to_dynamic(next))
        dict.insert(servers, name, to_dynamic(secrets))
      }
    }
  })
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

fn object_decoder() -> decode.Decoder(Object) {
  decode.dict(decode.string, decode.dynamic)
}

fn to_dynamic(value: Object) -> Dynamic {
  value
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn encode_json(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}

/// A field's value, or null when it is absent.
fn field(value: Object, key: String) -> Dynamic {
  dict.get(value, key) |> result.unwrap(term.json_null())
}

fn text(value: Object, key: String) -> Option(String) {
  decode_field(value, key, decode.string) |> option.from_result
}

fn decode_field(
  value: Object,
  key: String,
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  dict.get(value, key)
  |> result.try(fn(value) {
    decode.run(value, decoder) |> result.replace_error(Nil)
  })
}

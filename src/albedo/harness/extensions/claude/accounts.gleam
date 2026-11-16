//// Claude subscription credentials. Persistence and account bindings belong to
//// credentials; the token protocol and freshness policy belong here.

import albedo/harness/sdk/credentials
import albedo/harness/sdk/http
import albedo/harness/sdk/usage_feed
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_http/buffered
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Account {
  Account(
    access: String,
    refresh: String,
    expires: Option(Int),
    account_id: Option(String),
    email: Option(String),
  )
}

pub fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.field("type", decode.string)
  use access <- decode.optional_field("access", "", credentials.lenient_text())
  use refresh <- decode.optional_field(
    "refresh",
    "",
    credentials.lenient_text(),
  )
  use expires <- decode.optional_field(
    "expires",
    Some(0),
    decode.one_of(decode.map(decode.int, Some), [decode.success(None)]),
  )
  use id <- decode.optional_field(
    "accountId",
    None,
    decode.map(decode.string, Some),
  )
  use email <- decode.optional_field(
    "email",
    None,
    decode.map(decode.string, Some),
  )
  case kind {
    "oauth" -> decode.success(Account(access, refresh, expires, id, email))
    _ ->
      decode.failure(
        Account("", "", None, None, None),
        "Claude OAuth credential",
      )
  }
}

pub fn identity(account: Account) -> String {
  account_identity(account.account_id, account.email, account.refresh)
}

fn account_identity(
  id: Option(String),
  email: Option(String),
  refresh: String,
) -> String {
  case id, email {
    None, None -> credentials.fingerprint(refresh)
    None, Some(email) -> email
    Some(id), _ -> id
  }
}

/// Presence stops fallback, including empty or malformed legacy identity fields.
pub fn login_identity(credential: Dynamic) -> String {
  account_identity(
    present_text(credential, "accountId"),
    present_text(credential, "email"),
    credentials.text(credential, "refresh"),
  )
}

fn present_text(credential: Dynamic, field: String) -> Option(String) {
  case decode.run(credential, decode.at([field], decode.dynamic)) {
    Error(_) -> None
    Ok(value) -> Some(decode.run(value, decode.string) |> result.unwrap(""))
  }
}

pub fn select(
  home: String,
  session: String,
  profile: String,
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(
    credentials.accounts(home, "anthropic", decoder())
    |> result.replace_error(signed_out),
  )
  use values <- result.try(credentials.bound(home, profile, values))
  first(credentials.order("claude", values, session, identity, None), session)
}

const signed_out =
  "Claude is not authenticated; run /login and add a Claude account"

fn first(
  values: List(credentials.Stored(Account)),
  session: String,
) -> Result(credentials.Stored(Account), String) {
  case values {
    [] -> Error(signed_out)
    [stored, ..rest] -> {
      let value = credentials.value(stored)
      case value.access != "" && value.refresh != "" {
        False -> first(rest, session)
        True ->
          case renew(stored) {
            Error(_) -> first(rest, session)
            Ok(ready) -> {
              credentials.remember(
                "claude",
                session,
                identity(credentials.value(ready)),
              )
              Ok(ready)
            }
          }
      }
    }
  }
}

pub fn renew(
  stored: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  use _ <- result.try(valid_expiry(credentials.value(stored)))
  case
    option.unwrap(credentials.value(stored).expires, 0)
    > albedo_clock.system_ms() + 60_000
  {
    True -> Ok(stored)
    False ->
      credentials.renew(stored, decoder(), identity, encode, fn(current) {
        use _ <- result.try(valid_expiry(current))
        case
          option.unwrap(current.expires, 0) > albedo_clock.system_ms() + 60_000
        {
          True -> Ok(current)
          False ->
            case current.refresh {
              "" -> Error("stored Claude credential has no refresh token")
              refresh -> {
                use _ <- result.try(
                  case refresh == credentials.value(stored).refresh {
                    True -> Ok(Nil)
                    False -> Error("Claude credential changed during refresh")
                  },
                )
                use updated <- result.map(post(
                  [
                    #("grant_type", json.string("refresh_token")),
                    #("client_id", json.string(client_id)),
                    #("refresh_token", json.string(refresh)),
                  ],
                  "refresh",
                ))
                Account(
                  ..updated,
                  account_id: Some(identity(current)),
                  email: current.email,
                )
              }
            }
        }
      })
  }
}

fn valid_expiry(account: Account) -> Result(Nil, String) {
  case account.expires {
    Some(_) -> Ok(Nil)
    None -> Error("stored Claude credential is invalid")
  }
}

pub const client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

pub fn exchange(
  code: String,
  state: String,
  verifier: String,
  redirect: String,
) -> Result(Account, String) {
  post(
    [
      #("grant_type", json.string("authorization_code")),
      #("client_id", json.string(client_id)),
      #("code", json.string(code)),
      #("state", json.string(state)),
      #("redirect_uri", json.string(redirect)),
      #("code_verifier", json.string(verifier)),
    ],
    "exchange",
  )
}

fn post(
  fields: List(#(String, json.Json)),
  kind: String,
) -> Result(Account, String) {
  case
    http.post_json(
      "https://platform.claude.com/v1/oauth/token",
      [#("accept", "application/json")],
      json.object(fields),
      buffered.Timeouts(30_000, 10_000),
    )
  {
    Ok(#(200, body)) -> token(body)
    Ok(#(status, body)) ->
      Error(
        "Anthropic "
        <> kind
        <> " failed ("
        <> int.to_string(status)
        <> "): "
        <> {
          bit_array.to_string(body)
          |> result.unwrap("")
          |> scalars.take(2048)
        },
      )
    Error(_) -> Error("Anthropic token request failed")
  }
}

/// The provider accepts numeric expires_in and subtracts its five-minute margin.
pub fn token(body: BitArray) -> Result(Account, String) {
  let decoder = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.field("refresh_token", decode.string)
    use seconds <- decode.field(
      "expires_in",
      decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
    )
    decode.success(#(access, refresh, seconds))
  }
  use payload <- result.try(
    json.parse_bits(body, decode.dynamic)
    |> result.replace_error("Anthropic token response is invalid"),
  )
  case decode.run(payload, decoder) {
    Ok(#(access, refresh, seconds))
      if access != "" && refresh != "" && seconds >. 0.0
    ->
      Ok(Account(
        access,
        refresh,
        Some(
          albedo_clock.system_ms() + float.round(seconds *. 1000.0) - 300_000,
        ),
        Some(credentials.fingerprint(refresh)),
        None,
      ))
    _ -> Error("Anthropic token response is incomplete")
  }
}

pub fn encode(account: Account) -> json.Json {
  json.object([
    #("type", json.string("oauth")),
    #("access", json.string(account.access)),
    #("refresh", json.string(account.refresh)),
    #("expires", json.int(option.unwrap(account.expires, 0))),
    #("accountId", json.string(identity(account))),
  ])
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  credentials.accounts(home, "anthropic", decoder())
  |> result.unwrap([])
  |> list.filter(fn(stored) { credentials.value(stored).access != "" })
  |> list.map(fn(stored) {
    let current = case credentials.value(stored).refresh {
      "" -> stored
      _ -> renew(stored) |> result.unwrap(stored)
    }
    let value = credentials.value(current)
    #(
      identity(value),
      usage_feed.oauth_credential(
        value.access,
        [
          #("accountId", option.unwrap(value.account_id, "")),
          #("email", option.unwrap(value.email, "")),
        ],
        [],
      ),
    )
  })
  |> list.filter(fn(entry) { entry.0 != "" })
}

/// Resolve the subscription's server identity; native code only hashes the
/// session identifier after this HTTP response has been validated.
pub fn profile(
  access: String,
  session: String,
) -> Result(#(String, String, String), String) {
  case
    http.get(
      "https://api.anthropic.com/api/oauth/profile",
      [#("authorization", "Bearer " <> access), #("accept", "application/json")],
      buffered.Timeouts(30_000, 10_000),
    )
  {
    Ok(#(200, body)) -> {
      use payload <- result.try(
        json.parse_bits(body, decode.dynamic)
        |> result.replace_error("Claude profile response is invalid"),
      )
      case decode.run(payload, decode.at(["account", "uuid"], decode.string)) {
        Ok(uuid) ->
          case string.byte_size(uuid) == 36 {
            True -> Ok(#(uuid, device(uuid), ids.seeded_uuid(session)))
            False -> Error("Claude profile has no account UUID")
          }
        _ -> Error("Claude profile has no account UUID")
      }
    }
    _ -> Error("could not read Claude account profile")
  }
}

fn device(uuid: String) -> String {
  "albedo:claude-device:" <> digest.hex(digest.sha256(<<uuid:utf8>>))
}

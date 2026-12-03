//// A Honcho sign-in that refreshes itself. Canonical sign-in credentials live
//// under `accounts.honcho` in `creds.json`, with read-only fallback to the
//// legacy top-level `honcho` section for manual `apiKey` setups; an expired
//// legacy OAuth grant is promoted under the settings lock and refreshes through
//// `accounts.honcho`. Refresh tokens are single-use, so exchanges serialize
//// under `settings_store.lock` and the promotion is saved before the token is
//// used.

import albedo_bytes/ids
import albedo_clock
import albedo_http/buffered
import albedo_sdk/credentials
import albedo_sdk/http
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Refresh this long before the access token expires.
const skew_seconds = 120

pub const missing_message =
  "Sign in to Honcho or set honcho.apiKey in creds.json to a valid bearer key"

const refused_message = "Honcho sign-in was refused; sign in again"

pub type Grant {
  Grant(
    refresh_token: String,
    expires_at: Int,
    client_id: String,
    token_endpoint: String,
    scope: String,
    token_type: String,
  )
}

pub type Stored {
  Stored(access: String, grant: Option(Grant))
}

pub fn decoder() -> decode.Decoder(Stored) {
  use access <- decode.optional_field("apiKey", "", decode.string)
  use grant <- decode.optional_field(
    "oauth",
    None,
    decode.optional(grant_decoder()),
  )
  decode.success(Stored(access, grant))
}

fn grant_decoder() -> decode.Decoder(Grant) {
  use refresh_token <- decode.field("refreshToken", decode.string)
  use expires_at <- decode.optional_field("expiresAt", 0, decode.int)
  use client_id <- decode.optional_field("clientId", "", decode.string)
  use token_endpoint <- decode.optional_field(
    "tokenEndpoint",
    "",
    decode.string,
  )
  use scope <- decode.optional_field("scope", "write", decode.string)
  use token_type <- decode.optional_field("tokenType", "Bearer", decode.string)
  decode.success(Grant(
    refresh_token,
    expires_at,
    client_id,
    token_endpoint,
    scope,
    token_type,
  ))
}

fn now_seconds() -> Int {
  albedo_clock.system_ms() / 1000
}

/// Whether `access` can be sent without refreshing at `now` seconds.
pub fn fresh(access: String, grant: Grant, now: Int) -> Bool {
  access != "" && grant.expires_at - now > skew_seconds
}

type RefreshOutcome {
  Renewed(Stored)
  Unexpired(Stored)
  RefusedFailure
  TransientFailure(String)
}

/// Resolve the bearer token from canonical `accounts.honcho` first, falling
/// back read-only to the legacy top-level `honcho` section for static keys or
/// promoting expired legacy OAuth grants before refreshing them.
pub fn resolve(home: String, endpoint: String) -> Result(String, String) {
  use accounts <- result.try(credentials.accounts(home, "honcho", decoder()))
  case accounts {
    [_, ..] ->
      case credentials.order("honcho", accounts, "", fn(_) { "honcho" }, None) {
        [account, ..] -> account_access(account, endpoint)
        [] -> Error(refused_message)
      }
    [] ->
      case credentials.service(home, "honcho", decoder()) {
        Ok(stored) -> access(home, endpoint, stored)
        Error(_) -> Error(missing_message)
      }
  }
}

/// The bearer token to send: the stored access token when it is fresh, a
/// refreshed one when a grant can renew it (promoting legacy `honcho` grants
/// into `accounts.honcho`), or the stored token unchanged when no grant is
/// saved.
pub fn access(
  home: String,
  endpoint: String,
  stored: Stored,
) -> Result(String, String) {
  case stored.grant {
    None -> Ok(stored.access)
    Some(grant) ->
      case fresh(stored.access, grant, now_seconds()) {
        True -> Ok(stored.access)
        False -> refreshed(home, endpoint)
      }
  }
}

fn refreshed(home: String, endpoint: String) -> Result(String, String) {
  use account <- result.try(
    settings_store.lock(home, fn() { selected_for_refresh(home) }, fn(failure) {
      Error(settings_store.reason(failure, busy: "settings store is busy"))
    }),
  )
  account_access(account, endpoint)
}

fn selected_for_refresh(
  home: String,
) -> Result(credentials.Stored(Stored), String) {
  use saved <- result.try(credentials.accounts(home, "honcho", decoder()))
  use saved <- result.try(case saved {
    [_, ..] -> Ok(saved)
    [] -> {
      use stored <- result.try(
        credentials.service(home, "honcho", decoder())
        |> result.replace_error("Honcho credential is unavailable"),
      )
      use _ <- result.try(promote_legacy(home, stored))
      credentials.accounts(home, "honcho", decoder())
    }
  })
  credentials.order("honcho", saved, "", fn(_) { "honcho" }, None)
  |> list.first
  |> result.replace_error(refused_message)
}

/// Exchange the grant's refresh token for a new credential, without saving
/// it. Callers that hold the credential as an account let `credentials.renew`
/// save the result; the legacy fallback path promotes it into `accounts.honcho`.
fn exchange_outcome(
  endpoint: String,
  stored: Stored,
  grant: Grant,
) -> RefreshOutcome {
  let url = case grant.token_endpoint {
    "" -> endpoint <> "/oauth/token"
    saved -> saved
  }
  let fields = [
    #("grant_type", "refresh_token"),
    #("refresh_token", grant.refresh_token),
    #("client_id", grant.client_id),
  ]
  case http.post_form(url, [], fields, buffered.Timeouts(15_000, 15_000)) {
    Ok(#(status, body)) if status >= 200 && status < 300 ->
      case renewed(stored, body, now_seconds()) {
        Ok(next) -> Renewed(next)
        Error(reason) -> TransientFailure(reason)
      }
    Ok(#(status, body)) ->
      case credentials.refused(status, body) {
        True -> RefusedFailure
        False ->
          transient_outcome(
            stored,
            grant,
            "Honcho returned HTTP " <> int.to_string(status),
          )
      }
    Error(reason) -> transient_outcome(stored, grant, reason)
  }
}

fn transient_outcome(
  stored: Stored,
  grant: Grant,
  reason: String,
) -> RefreshOutcome {
  case transient(stored, grant, reason) {
    Ok(_) -> Unexpired(stored)
    Error(reason) -> TransientFailure(reason)
  }
}

/// The bearer token for a signed-in account, refreshing through
/// `credentials.renew` when its access token is stale so the rotation is
/// saved back onto that account, or marking `credentials.refuse` when the
/// refresh token is definitively rejected.
pub fn account_access(
  account: credentials.Stored(Stored),
  endpoint: String,
) -> Result(String, String) {
  let stored = credentials.value(account)
  case stored.grant {
    None -> Ok(stored.access)
    Some(grant) ->
      case fresh(stored.access, grant, now_seconds()) {
        True -> Ok(stored.access)
        False -> {
          let refused = process.new_subject()
          let renewed =
            credentials.renew(
              account,
              decoder(),
              fn(_) { "honcho" },
              patch,
              fn(current) {
                case current.grant {
                  None -> Ok(current)
                  Some(current_grant) ->
                    case fresh(current.access, current_grant, now_seconds()) {
                      // Another refresh landed while this one waited.
                      True -> Ok(current)
                      False ->
                        case
                          exchange_outcome(endpoint, current, current_grant)
                        {
                          Renewed(next) | Unexpired(next) -> Ok(next)
                          RefusedFailure -> {
                            process.send(refused, Nil)
                            Error(refused_message)
                          }
                          TransientFailure(reason) -> Error(reason)
                        }
                    }
                }
              },
            )
          case renewed, process.receive(refused, 0) {
            Ok(updated), _ -> Ok(credentials.value(updated).access)
            Error(reason), Ok(Nil) -> {
              let _ = credentials.refuse(account)
              Error(reason)
            }
            Error(reason), Error(Nil) -> Error(reason)
          }
        }
      }
  }
}

/// The fields `credentials.renew` merges onto a saved account.
pub fn patch(stored: Stored) -> json.Json {
  case stored.grant {
    Some(grant) ->
      json.object([
        #("apiKey", json.string(stored.access)),
        #(
          "oauth",
          json.object([
            #("refreshToken", json.string(grant.refresh_token)),
            #("expiresAt", json.int(grant.expires_at)),
            #("clientId", json.string(grant.client_id)),
            #("tokenEndpoint", json.string(grant.token_endpoint)),
            #("scope", json.string(grant.scope)),
            #("tokenType", json.string(grant.token_type)),
          ]),
        ),
      ])
    None -> json.object([#("apiKey", json.string(stored.access))])
  }
}

/// A refresh that could not be completed leaves a not-yet-expired token
/// usable; an expired one reports the failure.
fn transient(
  stored: Stored,
  grant: Grant,
  reason: String,
) -> Result(String, String) {
  case stored.access != "" && grant.expires_at > now_seconds() {
    True -> Ok(stored.access)
    False -> Error("Could not refresh the Honcho sign-in: " <> reason)
  }
}

/// The credential after a successful token response, keeping the saved
/// refresh token and grant fields the response does not repeat.
pub fn renewed(
  stored: Stored,
  body: BitArray,
  now: Int,
) -> Result(Stored, String) {
  use grant <- result.try(option.to_result(
    stored.grant,
    "Honcho credential has no sign-in to refresh",
  ))
  let tokens = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.optional_field(
      "refresh_token",
      grant.refresh_token,
      decode.string,
    )
    use expires_in <- decode.optional_field("expires_in", 3600, decode.int)
    use scope <- decode.optional_field("scope", grant.scope, decode.string)
    use token_type <- decode.optional_field(
      "token_type",
      grant.token_type,
      decode.string,
    )
    decode.success(#(access, refresh, expires_in, scope, token_type))
  }
  use #(access, refresh, expires_in, scope, token_type) <- result.try(
    json_tokens(body, tokens),
  )
  case access {
    "" -> Error("Honcho token response had no access token")
    _ ->
      Ok(Stored(
        access,
        Some(Grant(
          refresh,
          now + expires_in,
          grant.client_id,
          grant.token_endpoint,
          scope,
          token_type,
        )),
      ))
  }
}

fn json_tokens(
  body: BitArray,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  use text <- result.try(
    bit_array.to_string(body)
    |> result.replace_error("Honcho token response was not text"),
  )
  json.parse(text, decoder)
  |> result.replace_error("Honcho token response was not the expected shape")
}

/// The credential as saved under `honcho` in creds.json.
pub fn encode(stored: Stored) -> Dict(String, Dynamic) {
  case stored.grant {
    Some(grant) ->
      dict.from_list([
        #("apiKey", dynamic.string(stored.access)),
        #("oauth", grant_dynamic(grant)),
      ])
    None -> dict.from_list([#("apiKey", dynamic.string(stored.access))])
  }
}

/// The credential from a completed sign-in's token response. A sign-in
/// without a refresh token cannot renew itself, so it does not complete.
pub fn granted(
  tokens: Dict(String, Dynamic),
  client_id: String,
  token_endpoint: String,
  now: Int,
) -> Result(Stored, String) {
  let fields = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.field("refresh_token", decode.string)
    use expires_in <- decode.optional_field("expires_in", 3600, decode.int)
    use scope <- decode.optional_field("scope", "write", decode.string)
    use token_type <- decode.optional_field(
      "token_type",
      "Bearer",
      decode.string,
    )
    decode.success(#(access, refresh, expires_in, scope, token_type))
  }
  use #(access, refresh, expires_in, scope, token_type) <- result.try(
    decode.run(to_dynamic(tokens), fields)
    |> result.replace_error(
      "Honcho sign-in did not return a refreshable credential",
    ),
  )
  case access, refresh {
    "", _ | _, "" ->
      Error("Honcho sign-in did not return a refreshable credential")
    _, _ ->
      Ok(Stored(
        access,
        Some(Grant(
          refresh,
          now + expires_in,
          client_id,
          token_endpoint,
          scope,
          token_type,
        )),
      ))
  }
}

/// Moves the legacy `honcho` section, merged with `stored`, into
/// `accounts.honcho` in one write. The caller holds the settings lock.
fn promote_legacy(home: String, stored: Stored) -> Result(Nil, String) {
  credentials.promote_section(home, "honcho", fn(section) {
    Ok(legacy_account_entry(section, stored))
  })
}

fn legacy_account_entry(
  section: Dict(String, Dynamic),
  stored: Stored,
) -> Dict(String, Dynamic) {
  let merged = dict.merge(section, encode(stored))
  case dict.get(merged, "_albedo_account_id") {
    Ok(existing) ->
      case decode.run(existing, decode.string) {
        Ok("") | Error(_) ->
          dict.insert(
            merged,
            "_albedo_account_id",
            dynamic.string(ids.random_hex(16)),
          )
        Ok(_) -> merged
      }
    Error(_) ->
      dict.insert(
        merged,
        "_albedo_account_id",
        dynamic.string(ids.random_hex(16)),
      )
  }
}

fn grant_dynamic(grant: Grant) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("refreshToken"), dynamic.string(grant.refresh_token)),
    #(dynamic.string("expiresAt"), dynamic.int(grant.expires_at)),
    #(dynamic.string("clientId"), dynamic.string(grant.client_id)),
    #(dynamic.string("tokenEndpoint"), dynamic.string(grant.token_endpoint)),
    #(dynamic.string("scope"), dynamic.string(grant.scope)),
    #(dynamic.string("tokenType"), dynamic.string(grant.token_type)),
  ])
}

fn to_dynamic(values: Dict(String, Dynamic)) -> Dynamic {
  values
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

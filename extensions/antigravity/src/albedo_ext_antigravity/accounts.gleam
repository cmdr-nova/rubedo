//// Antigravity account policy. Handles travel with attempts, so an in-flight
//// limit cannot be attributed to a replacement credential with the same email.

import albedo_bytes/text as native_text
import albedo_clock
import albedo_ext_antigravity/errors
import albedo_ext_antigravity/family
import albedo_ext_antigravity/identity as client
import albedo_gemini/refusal as gemini_refusal
import albedo_model as types
import albedo_sdk/credential_store
import albedo_sdk/credentials
import albedo_sdk/google_oauth
import albedo_sdk/oauth
import albedo_sdk/settings_store
import albedo_sdk/usage_feed
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string

pub type Account {
  Account(
    tokens: google_oauth.Tokens,
    project: String,
    email: String,
    meters: Dict(String, Int),
    global: Int,
    /// Google suspended the account; it is never selected again.
    suspended: Bool,
  )
}

pub type Limited {
  Limited(
    account: String,
    until: String,
    next: String,
    lasting: Bool,
    meter: String,
    sibling_status: String,
    soon: Bool,
    /// Explicit profile membership can narrow the sibling advice.
    pinned: Bool,
  )
}

pub type Limit {
  Limit(until: Int, lasting: Bool, meter: Option(String))
}

const store = "google-antigravity"

const scope = "antigravity"

const signed_out =
  "Antigravity is not authenticated; run /login and add a Google account"

/// Saved accounts Google has not suspended.
fn usable(
  accounts: List(credentials.Stored(Account)),
) -> List(credentials.Stored(Account)) {
  list.filter(accounts, fn(account) { !credentials.value(account).suspended })
}

pub fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.field("type", decode.string)
  use tokens <- decode.then(google_oauth.decoder())
  use project <- decode.optional_field("projectId", "", decode.string)
  use email <- decode.optional_field("email", "", decode.string)
  use meters <- decode.optional_field(
    "limitedMeters",
    dict.new(),
    decode.one_of(decode.dict(decode.string, decode.dynamic), [
      decode.success(dict.new()),
    ])
      |> decode.map(fn(values) {
        values
        |> dict.to_list
        |> list.filter_map(fn(pair) {
          decode.run(pair.1, decode.int)
          |> result.map(fn(until) { #(pair.0, until) })
        })
        |> dict.from_list
      }),
  )
  use global <- decode.optional_field(
    "limitedUntil",
    0,
    decode.one_of(decode.int, [decode.success(0)]),
  )
  use suspended <- decode.optional_field(
    "suspended",
    False,
    decode.one_of(decode.dict(decode.string, decode.dynamic), [
      decode.success(dict.new()),
    ])
      |> decode.map(fn(record) { !dict.is_empty(record) }),
  )
  let account = Account(tokens, project, email, meters, global, suspended)
  case kind {
    "oauth" -> decode.success(account)
    _ -> decode.failure(account, "Google OAuth account")
  }
}

pub fn identity(account: Account) -> String {
  account_identity(account.email, account.tokens.refresh)
}

fn account_identity(email: String, refresh: String) -> String {
  case email {
    "" -> credentials.fingerprint(refresh)
    email -> string.lowercase(email)
  }
}

/// Login and locked credential reconciliation share the request identity rule.
pub fn login_identity(credential: Dynamic) -> String {
  account_identity(
    credentials.text(credential, "email"),
    credentials.text(credential, "refresh"),
  )
}

fn renew(
  account: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  google_oauth.renew(
    google_oauth.App(
      "Antigravity",
      client.client_id(),
      client.client_secret(),
      "https://oauth2.googleapis.com/token",
    ),
    account,
    decoder(),
    identity,
    fn(value) { value.tokens },
    fn(value, tokens) { Account(..value, tokens: tokens) },
    fn(value) {
      case
        value.project != ""
        && value.tokens.access != ""
        && value.tokens.refresh != ""
      {
        True -> Ok(Nil)
        False -> Error("stored Antigravity credential is invalid")
      }
    },
  )
}

pub fn all(home: String) -> Result(List(credentials.Stored(Account)), String) {
  credentials.accounts(home, store, decoder())
}

/// The profile's accounts that are not suspended. When every one of them is,
/// the error says so rather than asking for a sign-in.
fn candidates(
  home: String,
  profile: String,
) -> Result(List(credentials.Stored(Account)), String) {
  use accounts <- result.try(all(home) |> result.replace_error(signed_out))
  use bound <- result.try(credentials.bound(home, profile, accounts))
  case bound, usable(bound) {
    [account, ..], [] -> Error(suspended_out(credentials.value(account)))
    _, usable -> Ok(usable)
  }
}

fn suspended_out(account: Account) -> String {
  "Google suspended Antigravity for "
  <> label(account.email, "this Google account")
  <> ", and no other Google account can take over. Sign in again with /login after Google restores it, add another account, or use another provider"
}

fn label(email: String, fallback: String) -> String {
  case email {
    "" -> fallback
    email -> email
  }
}

pub fn select(
  home: String,
  session: String,
  profile: String,
  meter: Option(String),
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(candidates(home, profile))
  first_usable(
    credentials.order(scope, values, session, identity, meter),
    session,
  )
}

fn first_usable(
  values: List(credentials.Stored(Account)),
  session: String,
) -> Result(credentials.Stored(Account), String) {
  case values {
    [] -> Error(signed_out)
    [account, ..rest] ->
      case renew(account) {
        Error(_) -> first_usable(rest, session)
        Ok(fresh) -> {
          credentials.remember(
            scope,
            session,
            identity(credentials.value(fresh)),
          )
          Ok(fresh)
        }
      }
  }
}

/// Discovery renews accounts without selecting or remembering one.
pub fn discovery(home: String) -> Result(Account, String) {
  use values <- result.try(all(home))
  discover_first(usable(values))
}

fn discover_first(
  values: List(credentials.Stored(Account)),
) -> Result(Account, String) {
  case values {
    [] -> Error(signed_out)
    [account, ..rest] ->
      case renew(account) {
        Ok(fresh) -> Ok(credentials.value(fresh))
        Error(_) -> discover_first(rest)
      }
  }
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  all(home)
  |> result.unwrap([])
  |> usable
  |> list.filter(fn(account) {
    credentials.value(account).tokens.access != ""
    && identity(credentials.value(account)) != ""
  })
  |> list.map(fn(account) {
    let value = renew(account) |> result.unwrap(account) |> credentials.value
    #(
      identity(value),
      usage_feed.oauth_credential(
        value.tokens.access,
        [#("email", value.email)],
        case value.project {
          "" -> []
          project -> [#("projectId", json.string(project))]
        },
      ),
    )
  })
}

/// The quota poller's view of the sign-in accounts. A poll is the provider's
/// own view of the account's quota, so it is also what heals that account's
/// marks: a legacy `limitedUntil` is re-keyed to the meters its reset
/// matched, a meter at 100 percent is marked until the reset the report
/// names, and a mark the report has superseded is dropped.
pub fn quota_source() -> usage_feed.Source {
  usage_feed.Source(
    ..usage_feed.accounts_source("google-antigravity", quota),
    heal: heal,
  )
}

@internal
pub fn heal(
  home: String,
  account: String,
  limits: List(usage_feed.Limit),
) -> Nil {
  let readings =
    list.map(limits, fn(limit) {
      #(limit.id, limit.used_percent, limit.resets_at)
    })
  heal_stored(home, account, readings)
}

/// Reconciles one account's stored marks under the settings lock. An
/// unreadable store, a busy lock, or an account with nothing to change
/// leaves creds.json untouched.
fn heal_stored(
  home: String,
  account: String,
  readings: List(#(String, Option(Float), Option(Int))),
) -> Nil {
  settings_store.lock(
    credential_store.directory(home),
    fn() { heal_locked(credential_store.path(home), account, readings) },
    fn(_) { Nil },
  )
}

fn heal_locked(
  path: String,
  account: String,
  readings: List(#(String, Option(Float), Option(Int))),
) -> Nil {
  case credential_store.accounts(path) {
    Error(_) -> Nil
    Ok(data) ->
      case dict.get(data, store) {
        Error(_) -> Nil
        Ok(stored) -> heal_stored_entries(path, data, stored, account, readings)
      }
  }
}

fn heal_stored_entries(
  path: String,
  data: credential_store.Object,
  stored: Dynamic,
  account: String,
  readings: List(#(String, Option(Float), Option(Int))),
) -> Nil {
  let values =
    decode.run(stored, decode.list(decode.dynamic))
    |> result.unwrap([stored])
  let now = albedo_clock.system_ms()
  case
    list.try_fold(values, #(False, []), fn(acc, value) {
      heal_entry(acc, value, account, readings, now)
    })
  {
    Ok(#(True, updated)) -> {
      let updated = list.reverse(updated)
      let kept = case decode.run(stored, decode.list(decode.dynamic)) {
        Ok(_) -> credential_store.to_dynamic(updated)
        Error(_) ->
          list.first(updated) |> result.unwrap(credential_store.null())
      }
      let _saved =
        credential_store.put_accounts(path, dict.insert(data, store, kept))
      Nil
    }
    _ -> Nil
  }
}

fn heal_entry(
  acc: #(Bool, List(Dynamic)),
  value: Dynamic,
  account: String,
  readings: List(#(String, Option(Float), Option(Int))),
  now: Int,
) -> Result(#(Bool, List(Dynamic)), Nil) {
  let #(changed, updated) = acc
  case credential_store.object(value) {
    Ok(object) -> {
      use <- bool.guard(
        when: !heal_target(value, object, account),
        return: Ok(#(changed, [value, ..updated])),
      )
      use healed <- result.map(reconciled(object, value, readings, now))
      #(changed || healed != object, [
        credential_store.to_dynamic(healed),
        ..updated
      ])
    }
    Error(_) -> Ok(#(changed, [value, ..updated]))
  }
}

/// Whether a stored account is the one a poll reported, by login identity
/// or by email.
fn heal_target(
  value: Dynamic,
  object: credential_store.Object,
  account: String,
) -> Bool {
  login_identity(value) == account
  || case dict.get(object, "email") {
    Error(_) -> account == ""
    Ok(email) -> decode.run(email, decode.string) == Ok(account)
  }
}

fn reconciled(
  object: credential_store.Object,
  value: Dynamic,
  readings: List(#(String, Option(Float), Option(Int))),
  now: Int,
) -> Result(credential_store.Object, Nil) {
  // A stored `limitedMeters` that is not an object fails the heal at the
  // storage boundary, as it always has, instead of being overwritten.
  use _ <- result.try(case dict.get(object, "limitedMeters") {
    Ok(meters) -> credential_store.object(meters) |> result.replace(Nil)
    Error(_) -> Ok(Nil)
  })
  let #(remove_global, marked) = reconcile_marks(value, readings, now)
  let clean = case remove_global {
    True -> dict.delete(object, "limitedUntil")
    False -> object
  }
  Ok(case dict.is_empty(marked) {
    True -> dict.delete(clean, "limitedMeters")
    False ->
      dict.insert(clean, "limitedMeters", credential_store.to_dynamic(marked))
  })
}

pub fn expire(account: credentials.Stored(Account)) -> Nil {
  let _expired = credentials.expire(account)
  Nil
}

/// Records Google's suspension on the saved account, so no session selects it
/// again. Returns the Google account the profile moves to, or "" for none, and
/// Error when the mark could not be saved.
pub fn suspend(
  home: String,
  profile: String,
  account: credentials.Stored(Account),
  suspension: errors.Suspension,
) -> Result(String, Nil) {
  use _ <- result.map(
    credentials.renew(
      account,
      decoder(),
      identity,
      fn(_) {
        json.object([
          #(
            "suspended",
            json.object([
              #("reason", json.string("TOS_VIOLATION")),
              #("at", json.int(albedo_clock.system_ms())),
              #("appealUrl", json.string(suspension.appeal)),
            ]),
          ),
        ])
      },
      fn(current) { Ok(Account(..current, suspended: True)) },
    )
    |> result.replace_error(Nil),
  )
  let used = identity(credentials.value(account))
  let values = all(home) |> result.unwrap([]) |> usable
  credentials.bound(home, profile, values)
  |> result.unwrap([])
  |> credentials.order(scope, _, "", identity, None)
  |> list.find(fn(value) { identity(credentials.value(value)) != used })
  |> result.map(fn(value) {
    label(credentials.value(value).email, "another Google account")
  })
  |> result.unwrap("")
}

/// Records `limit` against `account`, counted on the meter its body named or
/// else `fallback`'s. A limit Google did not attribute to the account (a model
/// out of capacity for everyone) records nothing.
pub fn mark(
  home: String,
  profile: String,
  account: credentials.Stored(Account),
  limit: types.RateLimit,
  fallback: Option(String),
) -> Result(Limited, String) {
  use limit <- result.try(case limit {
    types.RateLimit(Some(kind), Some(until), scope) ->
      Ok(Limit(
        until,
        kind == types.Lasting,
        option.or(scope, meter_of(fallback)),
      ))
    _ -> Error("not_a_limit")
  })
  use _ <- result.try(credentials.mark(account, limit.until, limit.meter))
  let now = albedo_clock.system_ms()
  let values = all(home) |> result.unwrap([]) |> usable
  let pool = credentials.bound(home, profile, values) |> result.unwrap([])
  let used = identity(credentials.value(account))
  let next =
    credentials.order(scope, pool, "", identity, limit.meter)
    |> list.filter(fn(value) {
      identity(credentials.value(value)) != used
      && credentials.until(value, limit.meter) <= now
    })
  let next_label = case next {
    [] -> ""
    [value, ..] ->
      label(credentials.value(value).email, "another Google account")
  }
  let minutes = int.max(1, { limit.until - now + 59_999 } / 60_000)
  let duration = case minutes < 60 {
    True -> int.to_string(minutes) <> "m"
    False ->
      int.to_string(minutes / 60) <> "h" <> int.to_string(minutes % 60) <> "m"
  }
  let soon = limit.until - now <= 10_800_000
  let until =
    oauth.local_time(limit.until)
    <> case soon {
      True -> " (in " <> duration <> ")"
      False -> ""
    }
  Ok(Limited(
    credentials.value(account).email,
    until,
    next_label,
    limit.lasting,
    option.unwrap(limit.meter, ""),
    case next {
      [] -> sibling_status(values, used, now)
      _ -> ""
    },
    soon,
    list.length(pool) < list.length(values),
  ))
}

fn sibling_status(
  values: List(credentials.Stored(Account)),
  used: String,
  now: Int,
) -> String {
  values
  |> list.filter_map(fn(stored) {
    let value = credentials.value(stored)
    use _ <- result.try(case identity(value) == used {
      True -> Error(Nil)
      False -> Ok(Nil)
    })
    let active =
      dict.to_list(value.meters)
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.filter(fn(pair) { pair.1 > now })
    case active {
      [#(meter, until), ..] ->
        Ok(
          identity(value)
          <> " is limited on "
          <> meter_title(meter)
          <> " until "
          <> oauth.local_time(until)
          <> ".",
        )
      [] ->
        case dict.is_empty(value.meters) && value.global > now {
          True ->
            Ok(
              identity(value)
              <> " is limited until "
              <> oauth.local_time(value.global)
              <> ".",
            )
          False -> Error(Nil)
        }
    }
  })
  |> string.join(" ")
  |> fn(notes) {
    case notes {
      "" -> ""
      _ -> " " <> notes
    }
  }
}

pub fn meter_title(meter: String) -> String {
  case meter {
    "gemini" -> "Gemini"
    "claude" -> "Claude"
    "gpt-oss" -> "GPT-OSS"
    _ -> meter
  }
}

type LimitInput {
  LimitInput(
    quota: Bool,
    capacity: Bool,
    exhausted: Bool,
    model: Option(String),
    absolute: Option(Int),
    delay: Option(Int),
    retry: Option(Int),
  )
}

type DurationNumber {
  Whole(Int)
  Fraction(Float)
}

/// A Cloud Code Assist failure as one typed refusal: the account limits,
/// suspensions and verification requests Google's details name, a 400 that
/// refuses replayed thought signatures, and Google's codes otherwise.
pub fn refusal(status: Int, body: String) -> types.Error {
  case gemini_refusal.http(status, body) {
    types.Refused(reason, at, detail) ->
      types.Refused(refined(status, body, reason), at, detail)
    other -> other
  }
}

fn refined(status: Int, body: String, reason: types.Refusal) -> types.Refusal {
  case status, reason {
    401, _ -> reason
    400, _ ->
      case string.contains(string.lowercase(body), "signature") {
        True -> types.ReplayRejected
        False -> blocked(body, reason)
      }
    429, _ ->
      case parse_limit(body, None, albedo_clock.system_ms()) {
        Ok(Limit(until, lasting, meter)) ->
          types.RateLimited(types.RateLimit(
            Some(case lasting {
              True -> types.Lasting
              False -> types.Brief
            }),
            Some(until),
            meter,
          ))
        Error(Nil) -> types.RateLimited(types.RateLimit(None, None, None))
      }
    403, _ ->
      case errors.suspension(body) {
        Ok(errors.Suspension(message, appeal)) ->
          types.AccountBlocked(types.Suspended(message, appeal))
        Error(Nil) -> blocked(body, reason)
      }
    _, _ -> blocked(body, reason)
  }
}

/// A verification request names its link in the details of any status.
fn blocked(body: String, otherwise: types.Refusal) -> types.Refusal {
  case errors.verification_url(body) {
    Ok(url) if url != "" -> types.AccountBlocked(types.NeedsVerification(url))
    _ -> otherwise
  }
}

/// Interprets Google's account-limit response without changing stored marks.
/// Malformed details containers and numeric/Unicode conversion exceptions are refused.
pub fn parse_limit(
  body: String,
  fallback: Option(String),
  now_ms: Int,
) -> Result(Limit, Nil) {
  use input <- result.try(limit_input(body))
  let reset =
    first_reset([
      option.map(input.absolute, fn(at) { at - now_ms }),
      input.delay,
      input.retry,
    ])
  let meter = option.or(meter_of(input.model), meter_of(fallback))
  case input.capacity, input.quota, input.exhausted, reset {
    True, _, _, _ -> Error(Nil)
    _, True, _, None -> Ok(Limit(now_ms + 900_000, True, meter))
    _, True, _, Some(delay) -> Ok(Limit(now_ms + delay, True, meter))
    _, _, True, None -> Ok(Limit(now_ms + 30_000, False, meter))
    _, _, True, Some(delay) -> Ok(Limit(now_ms + delay, delay > 300_000, meter))
    _, _, _, _ -> Error(Nil)
  }
}

fn limit_input(body: String) -> Result(LimitInput, Nil) {
  use fields <- result.try(
    json.parse(
      body,
      decode.at(["error"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.replace_error(Nil),
  )
  use details <- result.try(case dict.get(fields, "details") {
    Error(_) -> Ok([])
    Ok(value) ->
      decode.run(value, decode.list(decode.dynamic))
      |> result.replace_error(Nil)
  })
  let details =
    list.filter_map(details, decode.run(
      _,
      decode.dict(decode.string, decode.dynamic),
    ))
  let reasons =
    list.filter_map(details, fn(detail) {
      read_text(detail, "reason") |> option.to_result(Nil)
    })
  let metadata =
    list.fold(details, dict.new(), fn(metadata, detail) {
      case
        dict.get(detail, "metadata")
        |> result.try(fn(value) {
          decode.run(value, decode.dict(decode.string, decode.dynamic))
          |> result.replace_error(Nil)
        })
      {
        Ok(next) -> dict.merge(metadata, next)
        Error(_) -> metadata
      }
    })
  use model <- result.try(case dict.get(metadata, "model") {
    Error(_) -> Ok(None)
    Ok(value) -> model_text(value)
  })
  use delay <- result.try(duration_ms(read_text(metadata, "quotaResetDelay")))
  let retry =
    list.find_map(details, fn(detail) { dict.get(detail, "retryDelay") })
    |> result.try(fn(value) {
      decode.run(value, decode.string) |> result.replace_error(Nil)
    })
    |> option.from_result
  use retry <- result.try(duration_ms(retry))
  let code =
    dict.get(fields, "code")
    |> result.try(fn(value) {
      decode.run(value, decode.int) |> result.replace_error(Nil)
    })
  Ok(LimitInput(
    list.contains(reasons, "QUOTA_EXHAUSTED"),
    list.contains(reasons, "MODEL_CAPACITY_EXHAUSTED"),
    code == Ok(429) || read_text(fields, "status") == Some("RESOURCE_EXHAUSTED"),
    model,
    absolute_reset(read_text(metadata, "quotaResetTimeStamp")),
    delay,
    retry,
  ))
}

fn read_text(
  fields: Dict(String, decode.Dynamic),
  key: String,
) -> Option(String) {
  dict.get(fields, key)
  |> result.try(fn(value) {
    decode.run(value, decode.string) |> result.replace_error(Nil)
  })
  |> option.from_result
}

fn model_text(value: decode.Dynamic) -> Result(Option(String), Nil) {
  case decode.run(value, decode.string) {
    Ok(text) -> Ok(Some(text))
    Error(_) ->
      case decode.run(value, decode.list(decode.dynamic)) {
        Error(_) -> Ok(None)
        Ok(_) -> native_text.from_characters(value)
      }
  }
}

fn meter_of(value: Option(String)) -> Option(String) {
  case value {
    None | Some("") -> None
    Some("claude") -> Some("claude")
    Some("gpt-oss") -> Some("gpt-oss")
    Some("gemini") -> Some("gemini")
    Some(model) -> Some(family.meter_of_id(model))
  }
}

fn absolute_reset(value: Option(String)) -> Option(Int) {
  option.then(value, fn(text) {
    albedo_clock.parse_rfc3339(text)
    |> option.from_result
  })
}

fn first_reset(values: List(Option(Int))) -> Option(Int) {
  list.find_map(values, fn(value) {
    case value {
      Some(value) if value > 0 -> Ok(value)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

// Preserve Google's permissive fragment matching and round only after summing.
fn duration_ms(value: Option(String)) -> Result(Option(Int), Nil) {
  case value {
    None -> Ok(None)
    Some(text) -> parse_duration_ms(text)
  }
}

fn parse_duration_ms(text: String) -> Result(Option(Int), Nil) {
  use pattern <- result.try(
    regexp.from_string("([0-9]+(?:\\.[0-9]+)?)(ms|h|m|s)")
    |> result.replace_error(Nil),
  )
  case regexp.scan(pattern, text) {
    [] -> Ok(None)
    parts -> {
      use parts <- result.map(list.try_map(parts, parse_duration_part))
      Some(case list.fold(parts, Whole(0), add_duration) {
        Whole(total) -> total
        Fraction(total) -> float.round(total)
      })
    }
  }
}

fn parse_duration_part(part: regexp.Match) -> Result(DurationNumber, Nil) {
  case part.submatches {
    [Some(number), Some(unit)] -> {
      use number <- result.map(duration_number(number))
      let scale = case unit {
        "h" -> 3_600_000
        "m" -> 60_000
        "s" -> 1000
        _ -> 1
      }
      case number {
        Whole(value) -> Whole(value * scale)
        Fraction(value) -> Fraction(value *. int.to_float(scale))
      }
    }
    _ -> Error(Nil)
  }
}

fn duration_number(text: String) -> Result(DurationNumber, Nil) {
  case string.contains(text, ".") {
    True -> float.parse(text) |> result.map(Fraction)
    False -> int.parse(text) |> result.map(Whole)
  }
  |> result.replace_error(Nil)
}

fn add_duration(total: DurationNumber, part: DurationNumber) -> DurationNumber {
  case total, part {
    Whole(total), Whole(part) -> Whole(total + part)
    Fraction(total), Fraction(part) -> Fraction(total +. part)
    Whole(total), Fraction(part) -> Fraction(int.to_float(total) +. part)
    Fraction(total), Whole(part) -> Fraction(total +. int.to_float(part))
  }
}

/// Pure policy for the existing native healing transaction. The native caller
/// retains the row and applies only the returned global removal and meter map.
pub fn reconcile_marks(
  raw: decode.Dynamic,
  readings: List(#(String, Option(Float), Option(Int))),
  now_ms: Int,
) -> #(Bool, Dict(String, Int)) {
  let global =
    decode.run(raw, decode.field("limitedUntil", decode.int, decode.success))
    |> option.from_result
  let meters =
    decode.run(
      raw,
      decode.optional_field(
        "limitedMeters",
        dict.new(),
        decode.dict(decode.string, decode.dynamic),
        decode.success,
      ),
    )
    |> result.unwrap(dict.new())
    |> dict.to_list
    |> list.filter_map(fn(pair) {
      decode.run(pair.1, decode.int)
      |> result.map(fn(until) { #(pair.0, until) })
    })
    |> dict.from_list
    |> dict.filter(fn(_, until) { until > now_ms })
  let meters = case global {
    None -> meters
    Some(until) ->
      list.fold(readings, meters, fn(meters, reading) {
        case reading.2 == Some(until) {
          True -> dict.insert(meters, reading.0, until)
          False -> meters
        }
      })
      |> dict.filter(fn(_, until) { until > now_ms })
  }
  #(
    option.is_some(global),
    list.fold(readings, meters, fn(meters, reading) {
      case reading.1, reading.2 {
        Some(used), Some(reset) if used >=. 100.0 && reset > now_ms ->
          dict.insert(meters, reading.0, reset)
        Some(used), Some(reset) if used <. 100.0 ->
          case dict.get(meters, reading.0) {
            Ok(until) if reset < until -> dict.delete(meters, reading.0)
            _ -> meters
          }
        _, _ -> meters
      }
    }),
  )
}

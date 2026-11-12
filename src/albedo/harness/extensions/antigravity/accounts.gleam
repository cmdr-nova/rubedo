//// Antigravity account policy. Handles travel with attempts, so an in-flight
//// limit cannot be attributed to a replacement credential with the same email.

import albedo/clock
import albedo/harness/credentials
import albedo/harness/google_oauth
import albedo/harness/oauth
import albedo/harness/usage_feed
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string

pub type Account {
  Account(
    tokens: google_oauth.Tokens,
    project: String,
    email: String,
    meters: Dict(String, Int),
    global: Int,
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
  case kind {
    "oauth" -> decode.success(Account(tokens, project, email, meters, global))
    _ ->
      decode.failure(
        Account(tokens, project, email, meters, global),
        "Google OAuth account",
      )
  }
}

pub fn identity(account: Account) -> String {
  case account.email {
    "" -> credentials.fingerprint(account.tokens.refresh)
    email -> string.lowercase(email)
  }
}

fn renew(
  account: credentials.Stored(Account),
) -> Result(credentials.Stored(Account), String) {
  google_oauth.renew(
    google_oauth.App(
      "Antigravity",
      client_id(),
      client_secret(),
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

fn candidates(
  home: String,
  profile: String,
) -> Result(List(credentials.Stored(Account)), String) {
  use accounts <- result.try(all(home) |> result.replace_error(signed_out))
  credentials.bound(home, profile, accounts)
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
  discover_first(values)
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

pub fn expire(account: credentials.Stored(Account)) -> Nil {
  let _ = credentials.expire(account)
  Nil
}

pub fn mark(
  home: String,
  profile: String,
  account: credentials.Stored(Account),
  body: String,
  fallback: Option(String),
) -> Result(Limited, String) {
  use limit <- result.try(
    parse_limit(body, fallback) |> result.replace_error("not_a_limit"),
  )
  use _ <- result.try(credentials.mark(account, limit.until, limit.meter))
  let now = clock.system_ms()
  let values = all(home) |> result.unwrap([])
  let pool = credentials.bound(home, profile, values) |> result.unwrap([])
  let used = identity(credentials.value(account))
  let next =
    credentials.order(scope, pool, "", identity, limit.meter)
    |> list.filter(fn(value) {
      identity(credentials.value(value)) != used
      && credentials.until(value, limit.meter) <= now
    })
  let label = case next {
    [] -> ""
    [value, ..] ->
      case credentials.value(value).email {
        "" -> "another Google account"
        email -> email
      }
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
    label,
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

@external(erlang, "albedo_antigravity", "limit")
fn parse_limit(body: String, fallback: Option(String)) -> Result(Limit, Nil)

@external(erlang, "albedo_antigravity", "client_id")
fn client_id() -> String

@external(erlang, "albedo_antigravity", "client_secret")
fn client_secret() -> String

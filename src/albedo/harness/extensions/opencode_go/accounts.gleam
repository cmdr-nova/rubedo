//// OpenCode Go's mixed Console subscription and plain-key policy.

import albedo/clock
import albedo/harness/credentials
import albedo/harness/http
import albedo/harness/oauth
import albedo/harness/rotation
import albedo/openai_api/catalog as model_catalog
import gleam/dynamic/decode
import gleam/float
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Subscription {
  Subscription(
    access: String,
    refresh: Option(String),
    expires: Int,
    server: String,
    account_id: String,
    org_id: String,
    email: String,
    org_name: String,
  )
}

pub type Credential {
  OAuth(Subscription)
  Key(String)
}

pub type Account {
  Account(
    credential: Credential,
    public_id: String,
    endpoint: String,
    label: String,
  )
}

type Profile {
  Profile(endpoint: String, inline: Bool, bound: Bool)
}

const store = "opencode-go"

const default_endpoint = "https://opencode.ai/inference/go/v1"

const default_console = "https://opencode.ai/console"

fn text() -> decode.Decoder(String) {
  decode.one_of(decode.string, [decode.success("")])
}

pub fn decoder() -> decode.Decoder(Account) {
  use kind <- decode.optional_field("type", "", text())
  use id <- decode.optional_field("_albedo_account_id", "", text())
  use endpoint <- decode.optional_field("endpoint", "", text())
  use label <- decode.optional_field("label", "", text())
  case kind {
    "oauth" -> {
      use access <- decode.optional_field("access", "", text())
      use refresh <- decode.optional_field(
        "refresh",
        None,
        decode.map(text(), Some),
      )
      use expires <- decode.optional_field(
        "expires",
        0,
        decode.one_of(decode.int, [decode.success(0)]),
      )
      use server <- decode.optional_field("server", "", text())
      use account_id <- decode.optional_field("accountId", "", text())
      use org_id <- decode.optional_field("orgId", "", text())
      use email <- decode.optional_field("email", "", text())
      use org_name <- decode.optional_field("orgName", "", text())
      decode.success(Account(
        OAuth(Subscription(
          access,
          refresh,
          expires,
          server,
          account_id,
          org_id,
          email,
          org_name,
        )),
        id,
        endpoint,
        label,
      ))
    }
    _ -> {
      use key <- decode.field("apiKey", decode.string)
      decode.success(Account(Key(key), id, endpoint, label))
    }
  }
}

fn first(values: List(String)) -> String {
  list.find(values, fn(v) { v != "" }) |> result.unwrap("")
}

fn profile(home: String, name: String) -> Result(Profile, String) {
  credentials.profile(home, name, {
    use endpoint <- decode.optional_field("baseUrl", "", text())
    use key <- decode.optional_field("apiKey", "", text())
    use id <- decode.optional_field(
      "accountId",
      None,
      decode.optional(decode.string),
    )
    use ids <- decode.optional_field(
      "accountIds",
      None,
      decode.optional(decode.list(decode.string)),
    )
    decode.success(Profile(
      model_catalog.root(
        first([
          endpoint,
          credentials.environment("OPENCODE_GO_BASE_URL"),
          default_endpoint,
        ]),
      ),
      key != "",
      id != None || ids != None,
    ))
  })
}

pub fn access(account: Account) -> String {
  case account.credential {
    Key(key) -> key
    OAuth(value) -> value.access
  }
}

pub fn org_id(account: Account) -> String {
  case account.credential {
    Key(_) -> ""
    OAuth(value) -> value.org_id
  }
}

pub fn identity(account: Account) -> String {
  case account.credential {
    Key(key) ->
      case key {
        "" -> ""
        key -> credentials.fingerprint(key)
      }
    OAuth(v) ->
      case v.account_id != "" && v.org_id != "" && v.account_id != v.org_id {
        True -> v.account_id <> ":" <> v.org_id
        False ->
          first([
            v.account_id,
            v.org_id,
            v.email,
            case option.unwrap(v.refresh, v.access) {
              "" -> ""
              token -> credentials.fingerprint(token)
            },
          ])
      }
  }
}

fn order_identity(account: Account) -> String {
  first([
    account.public_id,
    case access(account) {
      "" -> ""
      token -> credentials.fingerprint(token)
    },
  ])
}

pub fn label(account: Account) -> String {
  let fallback = case account.credential {
    Key(_) -> "OpenCode Go key"
    OAuth(v) ->
      case v.email != "" && v.org_name != "" {
        True -> v.email <> " · " <> v.org_name
        False -> first([v.email, v.org_name, v.account_id, "OpenCode Go"])
      }
  }
  first([account.label, fallback])
}

fn renew(account: credentials.Stored(Account)) -> credentials.Stored(Account) {
  case credentials.value(account).credential {
    Key(_) -> account
    OAuth(previous) ->
      case
        previous.expires > clock.system_ms() + 60_000
        || option.unwrap(previous.refresh, "") == ""
      {
        True -> account
        False ->
          credentials.renew(
            account,
            decoder(),
            identity,
            encode_patch,
            fn(current) {
              case current.credential {
                Key(_) -> Error("OpenCode Go credential changed during refresh")
                OAuth(value) ->
                  case value.expires > clock.system_ms() + 60_000 {
                    True -> Ok(current)
                    False ->
                      case value.refresh == previous.refresh {
                        False ->
                          Error("OpenCode Go credential changed during refresh")
                        True ->
                          refresh(value)
                          |> result.map(fn(updated) {
                            Account(..current, credential: OAuth(updated))
                          })
                      }
                  }
              }
            },
          )
          |> result.unwrap(account)
      }
  }
}

fn seconds() -> decode.Decoder(Int) {
  decode.one_of(decode.int, [
    decode.map(decode.float, fn(v) { float.round(v) }),
    decode.success(3600),
  ])
  |> decode.map(fn(v) {
    case v > 0 {
      True -> v
      False -> 3600
    }
  })
}

fn refresh(previous: Subscription) -> Result(Subscription, String) {
  let server =
    model_catalog.root(
      first([
        previous.server,
        credentials.environment("OPENCODE_CONSOLE_SERVER"),
        default_console,
      ]),
    )
  use #(status, body) <- result.try(http.post_json(
    server <> "/auth/device/token",
    [#("accept", "application/json"), #("user-agent", "albedo/1.0")],
    json.object([
      #("grant_type", json.string("refresh_token")),
      #("refresh_token", json.string(option.unwrap(previous.refresh, ""))),
      #("client_id", json.string("opencode-cli")),
    ]),
    http.Timeouts(30_000, 10_000),
  ))
  case status {
    200 -> {
      use #(access, refresh, expires, org) <- result.try(
        json.parse_bits(body, {
          use access <- decode.field("access_token", decode.string)
          use refresh <- decode.field("refresh_token", decode.string)
          use expires <- decode.optional_field("expires_in", 3600, seconds())
          use org <- decode.optional_field("org_id", "", text())
          decode.success(#(access, refresh, expires, org))
        })
        |> result.replace_error("OpenCode Go refresh response is invalid"),
      )
      case access != "" && refresh != "" {
        False -> Error("OpenCode Go refresh response is invalid")
        True ->
          Ok(
            Subscription(
              ..previous,
              access: access,
              refresh: Some(refresh),
              expires: clock.system_ms() + expires * 1000 - 60_000,
              org_id: first([org, previous.org_id]),
            ),
          )
      }
    }
    _ -> Error("OpenCode Go token refresh failed")
  }
}

fn encode_patch(account: Account) -> json.Json {
  case account.credential {
    Key(_) -> json.object([])
    OAuth(v) ->
      json.object([
        #("access", json.string(v.access)),
        #("refresh", json.string(option.unwrap(v.refresh, ""))),
        #("expires", json.int(v.expires)),
        #("orgId", json.string(v.org_id)),
      ])
  }
}

pub fn candidates(
  home: String,
  name: String,
) -> Result(List(credentials.Stored(Account)), String) {
  use profile <- result.try(profile(home, name))
  use values <- result.try(credentials.candidates_at(
    home,
    store,
    name,
    profile.endpoint,
    decoder(),
  ))
  use values <- result.try(case profile.inline, profile.bound {
    True, _ -> Ok(values)
    False, True -> credentials.bound(home, name, values)
    False, False -> {
      let oauth =
        list.filter(values, fn(v) {
          case credentials.value(v).credential {
            OAuth(_) -> True
            _ -> False
          }
        })
      let selected = list.filter(oauth, credentials.selected)
      let chosen = case selected {
        [] -> oauth
        _ -> selected
      }
      case chosen {
        [] ->
          Ok(
            list.filter(values, fn(v) {
              string.starts_with(credentials.public_id(v), "env:")
            })
            |> list.take(1),
          )
        _ -> Ok(list.take(chosen, 1))
      }
    }
  })
  let ready = list.map(values, renew)
  case list.all(ready, fn(v) { access(credentials.value(v)) != "" }) {
    True -> Ok(ready)
    False ->
      Error(
        "Profile's selected OpenCode Go account could not be refreshed; run /login",
      )
  }
}

pub fn endpoint(
  home: String,
  name: String,
  account: Account,
) -> Result(String, String) {
  profile(home, name)
  |> result.map(fn(p) { first([account.endpoint, p.endpoint]) })
}

pub fn select(
  home: String,
  name: String,
  session: String,
) -> Result(credentials.Stored(Account), String) {
  use values <- result.try(candidates(home, name))
  use account <- result.try(
    credentials.order(store, values, session, order_identity, None)
    |> list.first
    |> result.replace_error(
      "OpenCode Go is not authenticated; add an account or key in /login",
    ),
  )
  credentials.remember(
    store,
    session,
    order_identity(credentials.value(account)),
  )
  Ok(account)
}

pub fn limited(
  home: String,
  name: String,
  account: credentials.Stored(Account),
  body: String,
) -> Result(rotation.Limited, String) {
  let lasting =
    rotation.key_lasting(body)
    || list.any(
      ["usage_limit", "UsageLimit", "RateLimit", "monthly", "weekly", "rolling"],
      fn(v) { string.contains(body, v) },
    )
  let until =
    clock.system_ms()
    + case lasting {
      True -> 900_000
      False -> 30_000
    }
  use _ <- result.try(credentials.mark(account, until, None))
  let next =
    candidates(home, name)
    |> result.unwrap([])
    |> list.find(fn(v) {
      access(credentials.value(v)) != access(credentials.value(account))
      && credentials.until(v, None) <= clock.system_ms()
    })
    |> result.map(fn(v) { label(credentials.value(v)) })
    |> result.unwrap("")
  Ok(rotation.Limited("", oauth.local_time(until), next, lasting))
}

pub fn quota(home: String) -> List(#(String, json.Json)) {
  credentials.accounts(home, store, decoder())
  |> result.unwrap([])
  |> list.filter_map(fn(v) {
    let account = renew(v) |> credentials.value
    case account.credential {
      OAuth(_) ->
        case identity(account) != "" && string.trim(access(account)) != "" {
          True ->
            Ok(#(
              label(Account(..account, label: "")),
              json.object([
                #("kind", json.string("apiKey")),
                #("apiKey", json.string(string.trim(access(account)))),
              ]),
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

pub fn discovery(
  home: String,
  requested: String,
) -> Result(#(String, String), String) {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(p) { p.provider == store })
  let names = case profiles {
    [] -> [""]
    _ -> list.map(profiles, fn(p) { p.name })
  }
  let values =
    names
    |> list.flat_map(fn(name) {
      candidates(home, name)
      |> result.unwrap([])
      |> list.filter_map(fn(v) {
        let account = credentials.value(v)
        endpoint(home, name, account)
        |> result.map(fn(url) { #(url, access(account)) })
      })
    })
  let at =
    list.filter(values, fn(v) {
      model_catalog.root(v.0) == model_catalog.root(requested)
    })
  list.first(list.append(at, values))
  |> result.replace_error("no OpenCode Go API key found")
}

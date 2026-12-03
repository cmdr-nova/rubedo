//// Cloud Code Assist project provisioning during browser sign-in. Onboarding
//// polls the provider operation with the existing one-second/30-second budget.

import albedo_clock
import albedo_ext_antigravity/errors
import albedo_http/buffered
import albedo_sdk/credentials
import albedo_sdk/http
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri

pub type Context {
  Context(base: String, access: String, email: String, user_agent: String)
}

type Status {
  Status(
    project: String,
    current_tier: Bool,
    paid_tier: Bool,
    allowed: List(String),
    denied: List(Denial),
  )
}

type Denial {
  Denial(tier: String, reason: String, url: String)
}

type Operation {
  Complete
  Failed(String)
  Pending(String)
}

fn metadata() -> json.Json {
  json.object([#("ideType", json.string("ANTIGRAVITY"))])
}

pub fn discover(
  context: Context,
  progress: fn(String) -> Nil,
) -> Result(String, String) {
  progress("checking cloud code assist account status")
  use initial <- result.try(load(context))
  use _ <- result.try(eligible(initial))
  use _ <- result.try(case initial.current_tier {
    True -> Ok(Nil)
    False -> {
      progress("provisioning the antigravity free tier")
      let deadline = albedo_clock.monotonic_ms() + albedo_clock.delay_ms(30_000)
      use timeouts <- result.try(within(deadline))
      use operation <- result.try(call(
        context,
        timeouts,
        "/v1internal:onboardUser",
        Some(
          json.object([
            #("tierId", json.string("free-tier")),
            #("metadata", metadata()),
          ]),
        ),
        operation_decoder(),
      ))
      settle(context, operation, deadline)
    }
  })
  progress("refreshing cloud code assist project")
  use refreshed <- result.try(load(context))
  case refreshed.project {
    "" -> Error("loadCodeAssist did not return a cloudaicompanionProject")
    project -> Ok(project)
  }
}

fn load(context: Context) -> Result(Status, String) {
  use first <- result.try(call(
    context,
    default_timeouts,
    "/v1internal:loadCodeAssist",
    Some(
      json.object([
        #("metadata", metadata()),
      ]),
    ),
    status_decoder(),
  ))
  case first.paid_tier, first.project {
    False, project if project != "" ->
      call(
        context,
        default_timeouts,
        "/v1internal:loadCodeAssist",
        Some(
          json.object([
            #("cloudaicompanionProject", json.string(project)),
            #("metadata", metadata()),
          ]),
        ),
        status_decoder(),
      )
    _, _ -> Ok(first)
  }
}

fn eligible(status: Status) -> Result(Nil, String) {
  let denied =
    list.find(status.denied, fn(denial) {
      denial.tier == "free-tier" && denial.reason != ""
    })
  case list.contains(status.allowed, "free-tier"), denied {
    False, Ok(denial) ->
      Error(
        denial.reason
        <> case denial.url {
          "" -> ""
          url -> "\n" <> url
        },
      )
    _, _ -> Ok(Nil)
  }
}

fn settle(
  context: Context,
  operation: Operation,
  deadline: Int,
) -> Result(Nil, String) {
  case operation {
    Complete -> Ok(Nil)
    Failed(reason) -> Error(reason)
    Pending(name) ->
      case
        albedo_clock.monotonic_ms() + albedo_clock.delay_ms(1000) > deadline
      {
        True -> Error("onboardUser timed out")
        False -> {
          albedo_clock.sleep(1000)
          use timeouts <- result.try(within(deadline))
          use operation <- result.try(call(
            context,
            timeouts,
            "/v1internal/" <> name,
            None,
            operation_decoder(),
          ))
          settle(context, operation, deadline)
        }
      }
  }
}

fn status_decoder() -> decode.Decoder(Status) {
  use project <- decode.optional_field(
    "cloudaicompanionProject",
    "",
    credentials.lenient_text(),
  )
  use current <- decode.optional_field(
    "currentTier",
    False,
    decode.optional(decode.dynamic) |> decode.map(option.is_some),
  )
  use paid <- decode.optional_field(
    "paidTier",
    False,
    decode.optional(decode.dynamic) |> decode.map(option.is_some),
  )
  use allowed <- decode.optional_field(
    "allowedTiers",
    [],
    rows({
      use id <- decode.optional_field("id", "", credentials.lenient_text())
      decode.success(id)
    }),
  )
  use denied <- decode.optional_field(
    "ineligibleTiers",
    [],
    rows({
      use tier <- decode.optional_field(
        "tierId",
        "",
        credentials.lenient_text(),
      )
      use reason <- decode.optional_field(
        "reasonMessage",
        "",
        credentials.lenient_text(),
      )
      use url <- decode.optional_field(
        "validationUrl",
        "",
        credentials.lenient_text(),
      )
      decode.success(Denial(tier, reason, url))
    }),
  )
  decode.success(Status(project, current, paid, allowed, denied))
}

fn operation_decoder() -> decode.Decoder(Operation) {
  use done <- decode.optional_field(
    "done",
    False,
    decode.one_of(decode.bool, [decode.success(False)]),
  )
  use error <- decode.optional_field(
    "error",
    None,
    decode.one_of(
      {
        use message <- decode.optional_field(
          "message",
          "unknown error",
          credentials.lenient_text(),
        )
        decode.success(Some(message))
      },
      [decode.success(None)],
    ),
  )
  use response <- decode.optional_field(
    "response",
    False,
    decode.one_of(
      decode.dict(decode.string, decode.dynamic) |> decode.map(fn(_) { True }),
      [decode.success(False)],
    ),
  )
  use name <- decode.optional_field("name", "", credentials.lenient_text())
  decode.success(case done, error, response, name {
    True, Some(message), _, _ ->
      Failed("onboardUser operation failed: " <> message)
    True, None, True, _ -> Complete
    True, None, False, _ -> Failed("onboardUser returned no response")
    False, _, _, "" ->
      Failed("onboardUser returned an operation without a name")
    False, _, _, name -> Pending(name)
  })
}

fn rows(decoder: decode.Decoder(a)) -> decode.Decoder(List(a)) {
  decode.list(decode.dynamic)
  |> decode.map(fn(values) {
    list.filter_map(values, fn(value) { decode.run(value, decoder) })
  })
}

const default_timeouts = buffered.Timeouts(30_000, 10_000)

/// Request timeouts that end by `deadline`, so onboarding cannot run past its
/// scaled budget while a request is in flight.
fn within(deadline: Int) -> Result(buffered.Timeouts, String) {
  let remaining = deadline - albedo_clock.monotonic_ms()
  case remaining > 0 {
    False -> Error("onboardUser timed out")
    True ->
      Ok(buffered.Timeouts(
        int.min(default_timeouts.request_ms, remaining),
        int.min(default_timeouts.connect_ms, remaining),
      ))
  }
}

fn call(
  context: Context,
  timeouts: buffered.Timeouts,
  path: String,
  body: Option(json.Json),
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  let headers = [
    #("authorization", "Bearer " <> context.access),
    #("user-agent", context.user_agent),
  ]
  let response = case body {
    None -> http.get(context.base <> path, headers, timeouts)
    Some(body) -> http.post_json(context.base <> path, headers, body, timeouts)
  }
  use #(status, body) <- result.try(
    response
    |> result.replace_error(
      "could not reach "
      <> {
        uri.parse(context.base)
        |> result.map(fn(uri) { option.unwrap(uri.host, "") })
        |> result.unwrap("")
      },
    ),
  )
  case status {
    200 ->
      json.parse_bits(body, decoder)
      |> result.replace_error("Cloud Code Assist returned invalid JSON")
    _ ->
      case
        errors.verification_url(bit_array.to_string(body) |> result.unwrap(""))
      {
        Ok(url) ->
          Error(
            "Account verification required"
            <> case context.email {
              "" -> ""
              email -> " for " <> email
            }
            <> ". Visit "
            <> case url {
              "" -> "https://accounts.google.com"
              url -> url
            }
            <> " to continue, then sign in again.",
          )
        Error(_) -> Error(http.failure(path, status, body))
      }
  }
}

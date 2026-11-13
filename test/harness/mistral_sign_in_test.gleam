//// Mistral URL and PKCE invariants, plus scripted protocol transitions.
//// Queued input wakes make failure sequences deterministic without timer races.

import albedo/harness/extensions/mistral/sign_in
import albedo/harness/sdk/oauth
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list

const console = "https://console.mistral.ai"

const api = "https://console.mistral.ai/api"

pub fn returned_urls_must_stay_under_the_console_test() -> Nil {
  let cases = [
    #("https://console.mistral.ai/vibe/x", console, True),
    #("https://console.mistral.ai", console, True),
    #("https://console.mistral.ai/", console, True),
    #("https://console.mistral.ai/api/vibe/poll/1", api, True),
    #("https://console.mistral.ai/api", api, True),
    #("https://console.mistral.ai/api2/poll", api, False),
    #("https://console.mistral.ai/apix", api, False),
    #("https://console.mistral.ai/other", api, False),
    #("http://console.mistral.ai/api/p", api, False),
    #("HTTPS://console.mistral.ai/api/p", api, False),
    #("https://CONSOLE.mistral.ai/api/p", api, False),
    #("https://console.mistral.ai:443/api/p", api, False),
    #("https://evil.test/api/p", api, False),
    #("https://console.mistral.ai.evil.test/api/p", api, False),
    #("https://user@console.mistral.ai/api/p", api, True),
    #("https://console.mistral.ai/api/p?x=1#f", api, True),
    #("/api/p", api, False),
    #("not a url", api, False),
    #("http://127.0.0.1:8080/api/vibe/p", "http://127.0.0.1:8080/api", True),
    #("http://127.0.0.1:8081/api/vibe/p", "http://127.0.0.1:8080/api", False),
    #("http://127.0.0.1/api/vibe/p", "http://127.0.0.1:8080/api", False),
    #("https://console.mistral.ai/api/../x", api, True),
    #("https://console.mistral.ai/api/%2e%2e/x", api, True),
  ]
  assert list.filter(cases, fn(case_) {
      sign_in.under(case_.0, case_.1) != case_.2
    })
    == []
}

pub fn pkce_uses_unpadded_url_safe_base64_test() -> Nil {
  assert sign_in.verifier(<<0, 1, 2, 250, 251, 252, 253, 254, 255>>)
    == "AAEC-vv8_f7_"
  assert sign_in.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  assert sign_in.verifier(<<0:size(512)>>) |> string_length == 86
}

pub fn request_bodies_keep_their_field_order_test() -> Nil {
  assert oauth.json_encode([
      #("code_challenge", json.string("ch")),
      #("code_challenge_method", json.string("S256")),
    ])
    == "{\"code_challenge\":\"ch\",\"code_challenge_method\":\"S256\"}"
  assert oauth.json_encode([
      #("exchange_token", json.string("tok")),
      #(
        "code_verifier",
        json.string("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
      ),
    ])
    == "{\"code_verifier\":\"dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk\",\"exchange_token\":\"tok\"}"
}

pub fn a_minted_key_is_stored_as_a_labelled_key_account_test() -> Nil {
  assert sign_in.credential("sk-mistral-123456")
    == dict.from_list([
      #("type", dynamic.string("key")),
      #("apiKey", dynamic.string("sk-mistral-123456")),
      #("endpoint", dynamic.string("")),
      #("label", dynamic.string("Mistral sign-in b520d414")),
    ])
}

@external(erlang, "erlang", "byte_size")
fn string_length(text: String) -> Int

type Server

type Request =
  #(String, String, String)

@external(erlang, "albedo_mistral_sign_in_test_support", "with_server")
fn with_server(
  expires: String,
  polls: List(#(Int, String)),
  origin: String,
  body: fn(String, Server) -> a,
) -> a

@external(erlang, "albedo_mistral_sign_in_test_support", "requests")
fn requests(server: Server) -> List(Request)

@external(erlang, "albedo_mistral_sign_in_test_support", "queue_inputs")
fn queue_inputs(count: Int) -> Nil

@external(erlang, "albedo_mistral_sign_in_test_support", "expires_in")
fn expires_in(seconds: Int) -> String

const failure = #(500, "{\"error\":\"busy\"}")

const pending = #(200, "{\"status\":\"pending\"}")

const completed = #(200, "{\"status\":\"completed\",\"exchange_token\":\"tok\"}")

/// Runs a sign-in against a fake console. Each queued input ends one poll
/// wait at once, as a person's input to the sign-in would.
fn run(
  expires_at: String,
  polls: List(#(Int, String)),
  poll_origin: String,
  inputs: Int,
) -> #(Result(dict.Dict(String, dynamic.Dynamic), String), List(Request)) {
  use base, server <- with_server(expires_at, polls, poll_origin)
  let outcome = case sign_in.device_start_at(base <> "/") {
    Ok(#(url, _, complete)) -> {
      assert url == base <> "/vibe/x"
      queue_inputs(inputs)
      complete(fn(_) { Nil })
    }
    Error(reason) -> Error(reason)
  }
  let seen = requests(server)
  #(outcome, seen)
}

pub fn a_pending_answer_resets_the_failure_count_test() -> Nil {
  let #(outcome, seen) =
    run(
      expires_in(600),
      [failure, failure, pending, failure, failure, completed],
      "",
      6,
    )
  assert outcome == Ok(sign_in.credential("sk-mistral-123456"))
  let assert [#("POST", "/api/vibe/sign-in", start), ..rest] = seen
  let assert [#("POST", "/api/vibe/sign-in/p1/exchange", exchange)] =
    list.filter(rest, fn(request) { request.0 == "POST" })
  assert list.length(rest) == 7
  // The exchange proves the verifier behind the challenge sent at the start.
  let assert Ok(challenge) =
    json.parse(start, {
      use challenge <- decode.field("code_challenge", decode.string)
      use method <- decode.field("code_challenge_method", decode.string)
      assert method == "S256"
      decode.success(challenge)
    })
  let assert Ok(verifier) =
    json.parse(exchange, {
      use token <- decode.field("exchange_token", decode.string)
      use verifier <- decode.field("code_verifier", decode.string)
      assert token == "tok"
      decode.success(verifier)
    })
  assert sign_in.challenge(verifier) == challenge
}

pub fn three_failures_in_a_row_end_the_sign_in_test() -> Nil {
  let #(outcome, seen) =
    run(expires_in(600), [failure, failure, failure, completed], "", 3)
  assert outcome
    == Error("Mistral sign-in status failed (500): {\"error\":\"busy\"}")
  assert list.length(seen) == 4
}

pub fn a_poll_url_off_the_console_is_refused_test() -> Nil {
  let #(outcome, seen) = run(expires_in(600), [], "http://127.0.0.2:1", 0)
  assert outcome == Error("Mistral sign-in returned an unexpected URL.")
  assert list.length(seen) == 1
}

// Boundary arithmetic is deterministic here; scheduler timing cannot test it.
pub fn console_expiry_uses_a_monotonic_duration_test() -> Nil {
  assert sign_in.expiry_deadline("2026-01-01T00:00:01Z", 1_767_225_600_000, 123)
    == 1123
  assert sign_in.expiry_deadline("bad", 1_767_225_600_000, 123) == 600_123
  assert sign_in.expiry_deadline("2026-01-01T00:00:00Z", 1_767_225_600_000, 123)
    == 600_123
}

pub fn terminal_and_malformed_statuses_never_exchange_test() -> Nil {
  let cases = [
    #(410, "{}", "Mistral sign-in expired."),
    #(200, "{\"status\":\"expired\"}", "Mistral sign-in expired."),
    #(200, "{\"status\":\"denied\"}", "Mistral sign-in was denied."),
    #(
      200,
      "{\"status\":\"error\",\"message\":\"refused\"}",
      "Mistral sign-in failed: refused",
    ),
    #(200, "{\"status\":\"error\",\"message\":42}", "Mistral sign-in failed."),
    #(
      200,
      "{\"status\":\"completed\",\"exchange_token\":\"\"}",
      "Mistral sign-in returned an unknown state.",
    ),
    #(200, "not json", "Mistral sign-in returned an unknown state."),
  ]
  list.each(cases, fn(case_) {
    let #(outcome, seen) = run(expires_in(600), [#(case_.0, case_.1)], "", 1)
    assert outcome == Error(case_.2)
    assert list.length(seen) == 2
  })
}

// Cancellation must terminate the real OAuth completion worker before polling.
@external(erlang, "albedo_mistral_sign_in_test_support", "cancellation")
pub fn cancellation_stops_the_poll_worker_without_saving_a_key_test() -> Nil

//// stream_http's own budgets and refusals over a real socket. A first-event
//// deadline under keepalive comments, and a refusal before connecting, need
//// a server whose timing the fake E2E provider does not control.

import albedo_ext_mcp/http as mcp_http
import albedo_http
import albedo_model as types
import albedo_model/refusal
import albedo_model_stream/http
import albedo_openai
import albedo_openai/stream as reducer
import albedo_protect
import gleam/option.{None, Some}
import gleam/string_tree
import gleeunit/should

type Fixture

@external(erlang, "albedo_stream_http_fixture", "start")
fn start() -> Fixture

@external(erlang, "albedo_stream_http_fixture", "start")
fn start_silent(mode: Silent) -> Fixture

type Silent {
  Silent
}

@external(erlang, "albedo_stream_http_fixture", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_stream_http_fixture", "stop")
fn stop(fixture: Fixture) -> Nil

/// A direct route that trusts OTP's store, with no budget cap.
fn direct() -> http.Transport {
  http.Transport(albedo_http.options(), None)
}

/// Nothing listens on port 1, so reaching it would fail as a connection
/// error rather than the refusal of the headers.
const closed = "http://127.0.0.1:1/v1/responses"

pub fn invalid_headers_are_nonretryable_for_streams_and_bodies_test() -> Nil {
  let headers = [#("Authorization", "fixture-secret\r\nx-injected: yes")]
  let expected = Error(types.InvalidRequest("invalid HTTP headers"))
  albedo_openai.exchange(
    albedo_openai.Exchange(
      closed,
      headers,
      string_tree.new(),
      timeout_ms: 1000,
      first_event_timeout_ms: None,
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    direct(),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(expected)
  http.with_body(
    http.Exchange(
      closed,
      headers,
      string_tree.new(),
      1000,
      None,
      65_536,
      refusal: refusal.openai,
    ),
    direct(),
    65_536,
    True,
    fn(_) { types.Continue },
    fn(_) { Ok(Nil) },
  )
  |> should.equal(Error(types.InvalidRequest("invalid HTTP headers")))
  mcp_http.describe(albedo_http.InvalidHeaders)
  |> should.equal("the MCP request headers are invalid")
}

/// Keepalive comments carry no event, so they hold off the idle budget but
/// not the first-event deadline.
pub fn the_first_event_deadline_outlasts_keepalives_test() -> Nil {
  // Cold transport loading can consume the entire first-event budget under
  // CPU contention. Read real headers before measuring keepalive handling.
  prepare_transport()
  let fixture = start()
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  albedo_openai.exchange(
    albedo_openai.Exchange(
      url(fixture),
      [],
      string_tree.new(),
      timeout_ms: 2000,
      first_event_timeout_ms: Some(300),
      max_event_bytes: 65_536,
      require_event_stream: True,
      refusal: refusal.openai,
    ),
    direct(),
    reducer.reducer(types.Responses),
    fn(_) { types.Continue },
  )
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 300)))
}

/// A provider that accepts the connection and never sends its headers
/// times out awaiting headers: the request was never accepted, so the retry
/// ladder may send it again in full (provider_timeout_test keeps the case of
/// silence after the headers).
pub fn silence_before_the_headers_times_out_awaiting_headers_test() -> Nil {
  prepare_transport()
  let fixture = start_silent(Silent)
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  let outcome =
    albedo_openai.exchange(
      albedo_openai.Exchange(
        url(fixture),
        [],
        string_tree.new(),
        timeout_ms: 300,
        first_event_timeout_ms: None,
        max_event_bytes: 65_536,
        require_event_stream: True,
        refusal: refusal.openai,
      ),
      direct(),
      reducer.reducer(types.Responses),
      fn(_) { types.Continue },
    )
  outcome |> should.equal(Error(types.Timeout(types.AwaitingHeaders, 300)))
  let assert Error(types.Timeout(phase, _)) = outcome
  types.accepted(phase) |> should.be_false
}

fn prepare_transport() -> Nil {
  let fixture = start()
  use <- albedo_protect.finally(after: fn() { stop(fixture) })
  let assert Ok(connection) =
    albedo_http.open(
      albedo_http.options(),
      url(fixture),
      [],
      string_tree.new(),
      2000,
    )
  use <- albedo_http.with_connection(connection)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  Nil
}

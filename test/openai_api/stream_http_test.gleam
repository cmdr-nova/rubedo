//// stream_http's own budgets and refusals over a real socket. A first-event
//// deadline under keepalive comments, and a refusal before connecting, need
//// a server whose timing the fake E2E provider does not control.

import albedo/harness/extensions/mcp/http as mcp_http
import albedo/openai_api
import albedo/openai_api/refusal
import albedo/openai_api/stream as reducer
import albedo/openai_api/stream_http
import albedo/openai_api/types
import albedo_http
import gleam/option.{None, Some}
import gleam/string_tree
import gleeunit/should

type Fixture

@external(erlang, "albedo_stream_http_fixture", "start")
fn start() -> Fixture

@external(erlang, "albedo_stream_http_fixture", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_stream_http_fixture", "stop")
fn stop(fixture: Fixture) -> Nil

/// A direct route that trusts OTP's store, with no budget cap.
fn direct() -> stream_http.Transport {
  stream_http.Transport(albedo_http.options(), None)
}

/// Nothing listens on port 1, so reaching it would fail as a connection
/// error rather than the refusal of the headers.
const closed = "http://127.0.0.1:1/v1/responses"

pub fn invalid_headers_are_nonretryable_for_streams_and_bodies_test() -> Nil {
  let headers = [#("Authorization", "fixture-secret\r\nx-injected: yes")]
  let expected = Error(types.InvalidRequest("invalid HTTP headers"))
  openai_api.exchange(
    openai_api.Exchange(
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
  stream_http.with_body(
    stream_http.Exchange(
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
  let fixture = start()
  openai_api.exchange(
    openai_api.Exchange(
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
  stop(fixture)
}

//// These real loopback probes catch pre-write admission, process-local scope,
//// and pooled implicit replay bugs. Daemon E2E cannot insert a trusted host
//// callback between socket acquisition and the first HTTP write.

import albedo/harness/extensions/bedrock/converse_http
import albedo/openai_api
import albedo/openai_api/refusal
import albedo/openai_api/stream
import albedo/openai_api/transport
import albedo/openai_api/types
import albedo_clock
import gleam/option.{None}
import gleam/result
import gleam/string_tree
import gleeunit/should

type Fixture

type Mode {
  KeepAlive
  DropSecond
}

@external(erlang, "albedo_transport_request_guard_fixture", "start")
fn start(mode: Mode) -> Fixture

@external(erlang, "albedo_transport_request_guard_fixture", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_transport_request_guard_fixture", "stop")
fn stop(fixture: Fixture) -> Nil

@external(erlang, "albedo_transport_request_guard_fixture", "connected")
fn connected(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_transport_request_guard_fixture", "closed")
fn closed(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_transport_request_guard_fixture", "requested")
fn requested(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_transport_request_guard_fixture", "stats")
fn stats(fixture: Fixture) -> #(Int, Int, Int)

@external(erlang, "albedo_transport_request_guard_fixture", "record")
fn record(event: String) -> Nil

@external(erlang, "albedo_transport_request_guard_fixture", "events")
fn events() -> List(String)

@external(erlang, "albedo_transport_request_guard_fixture", "raise_guard")
fn raise_guard() -> Result(Nil, String)

@external(erlang, "albedo_transport_request_guard_fixture", "caught")
fn caught(run: fn() -> value) -> Bool

@external(erlang, "albedo_transport_request_guard_fixture", "isolated")
fn isolated(run: fn() -> value) -> value

@external(erlang, "albedo_transport_request_guard_fixture", "close_client_socket")
fn close_client_socket(fixture: Fixture) -> Result(Nil, String)

fn open(fixture: Fixture) -> Result(transport.Connection, transport.Error) {
  transport.open(url(fixture), [], string_tree.from_string("payload"), 2000)
}

fn get(fixture: Fixture) -> Result(BitArray, transport.Error) {
  use connection <- result.try(open(fixture))
  use <- transport.with_connection(connection)
  let assert Ok(transport.Headers(200, _, False)) =
    transport.receive(connection)
  let assert Ok(transport.Data(bytes, True)) = transport.receive(connection)
  connected(fixture, 1) |> should.be_true
  Ok(bytes)
}

fn refuse(fixture: Fixture, count: Int, reason: String) -> Result(Nil, String) {
  connected(fixture, count) |> should.be_true
  Error(reason)
}

fn expect_refused(fixture: Fixture, count: Int, reason: String) -> Nil {
  let assert Error(error) = open(fixture)
  error |> should.equal(transport.RequestRefused(reason))
  closed(fixture, count) |> should.be_true
}

pub fn rejection_sees_connected_peer_and_writes_zero_bytes_test() -> Nil {
  let fixture = start(KeepAlive)
  transport.with_request_guard(
    fn() { refuse(fixture, 1, "not admitted") },
    fn() { expect_refused(fixture, 1, "not admitted") },
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  stop(fixture)
}

pub fn raised_guard_has_safe_constant_and_discards_socket_test() -> Nil {
  let fixture = start(KeepAlive)
  transport.with_request_guard(
    fn() {
      connected(fixture, 1) |> should.be_true
      raise_guard()
    },
    fn() { expect_refused(fixture, 1, "request guard failed") },
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  // A failed guard must not leak into the next ordinary logical call.
  get(fixture) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  connected(fixture, 2) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stop(fixture)
}

pub fn next_logical_request_checks_new_guard_and_reuses_socket_test() -> Nil {
  let fixture = start(KeepAlive)
  transport.with_request_guard(
    fn() {
      connected(fixture, 1) |> should.be_true
      record("first")
      Ok(Nil)
    },
    fn() { get(fixture) },
  )
  |> should.equal(Ok(<<"ok">>))
  transport.with_request_guard(
    fn() {
      record("second")
      Ok(Nil)
    },
    fn() { get(fixture) },
  )
  |> should.equal(Ok(<<"ok">>))
  requested(fixture, 2) |> should.be_true
  stats(fixture).0 |> should.equal(1)
  stats(fixture).1 |> should.equal(2)
  events() |> should.equal(["first", "second"])
  stop(fixture)
}

pub fn cached_socket_rejection_has_no_fresh_fallback_or_http_write_test() -> Nil {
  let fixture = start(KeepAlive)
  get(fixture) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  let before = stats(fixture)
  transport.with_request_guard(
    fn() {
      record("rejected")
      refuse(fixture, 1, "expired")
    },
    fn() { expect_refused(fixture, 1, "expired") },
  )
  stats(fixture) |> should.equal(before)
  events() |> should.equal(["rejected"])
  stop(fixture)
}

pub fn guarded_cached_send_failure_has_no_fresh_fallback_test() -> Nil {
  let fixture = start(KeepAlive)
  get(fixture) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  let before = stats(fixture)
  transport.with_request_guard(
    fn() {
      record("closed before write")
      close_client_socket(fixture)
    },
    fn() {
      let assert Error(transport.TransportError(_)) = open(fixture)
      Nil
    },
  )
  closed(fixture, 1) |> should.be_true
  stats(fixture) |> should.equal(before)
  events() |> should.equal(["closed before write"])
  stop(fixture)
}

pub fn cached_close_before_response_never_replays_guarded_request_test() -> Nil {
  let fixture = start(DropSecond)
  get(fixture) |> should.equal(Ok(<<"ok">>))
  transport.with_request_guard(
    fn() {
      record("once")
      Ok(Nil)
    },
    fn() {
      let assert Ok(connection) = open(fixture)
      let response = transport.receive(connection)
      transport.close(connection)
      let assert Error(transport.TransportError(_)) = response
      Nil
    },
  )
  closed(fixture, 1) |> should.be_true
  stats(fixture).0 |> should.equal(1)
  stats(fixture).1 |> should.equal(2)
  events() |> should.equal(["once"])
  // A new logical call may connect afresh and run a new admission check.
  transport.with_request_guard(
    fn() {
      connected(fixture, 2) |> should.be_true
      record("fresh logical call")
      Ok(Nil)
    },
    fn() { get(fixture) },
  )
  |> should.equal(Ok(<<"ok">>))
  events() |> should.equal(["fresh logical call"])
  requested(fixture, 3) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stop(fixture)
}

pub fn ordinary_cached_close_still_replays_on_fresh_connection_test() -> Nil {
  let fixture = start(DropSecond)
  get(fixture) |> should.equal(Ok(<<"ok">>))
  get(fixture) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 3) |> should.be_true
  connected(fixture, 2) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stats(fixture).1 |> should.equal(3)
  stop(fixture)
}

pub fn scopes_nest_restore_after_returns_and_raises_and_stay_process_local_test() -> Nil {
  let fixture = start(KeepAlive)
  transport.with_request_guard(fn() { Error("outer") }, fn() {
    transport.with_request_guard(fn() { Error("inner") }, fn() {
      expect_refused(fixture, 1, "inner")
      "returned value"
    })
    |> should.equal("returned value")
    expect_refused(fixture, 2, "outer")
    caught(fn() {
      transport.with_request_guard(fn() { Error("inner") }, fn() {
        raise_guard()
      })
    })
    |> should.be_true
    expect_refused(fixture, 3, "outer")
    isolated(fn() { get(fixture) }) |> should.equal(Ok(<<"ok">>))
  })
  caught(fn() {
    transport.with_request_guard(fn() { Error("leaked") }, fn() {
      raise_guard()
    })
  })
  |> should.be_true
  get(fixture) |> should.equal(Ok(<<"ok">>))
  stop(fixture)
}

pub fn expired_prewrite_authorization_refuses_without_shortening_timeout_test() -> Nil {
  let fixture = start(KeepAlive)
  let expires_at = albedo_clock.monotonic_ms() - 1
  transport.with_request_guard(
    fn() {
      connected(fixture, 1) |> should.be_true
      case albedo_clock.monotonic_ms() >= expires_at {
        True -> Error("authorization expired")
        False -> Ok(Nil)
      }
    },
    fn() { expect_refused(fixture, 1, "authorization expired") },
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  stop(fixture)
}

fn exchange(fixture: Fixture) -> openai_api.Exchange {
  openai_api.Exchange(
    url(fixture),
    [],
    string_tree.new(),
    2000,
    None,
    65_536,
    True,
    refusal: refusal.openai,
  )
}

pub fn refusal_maps_to_nonretryable_invalid_request_for_sse_and_converse_test() -> Nil {
  let fixture = start(KeepAlive)
  transport.with_request_guard(fn() { Error("not admitted") }, fn() {
    openai_api.exchange(
      exchange(fixture),
      stream.reducer(types.Responses),
      fn(_) { types.Continue },
    )
    |> should.equal(Error(types.InvalidRequest("not admitted")))
    closed(fixture, 1) |> should.be_true
    converse_http.exchange(
      exchange(fixture),
      stream.reducer(types.Responses),
      fn(_) { types.Continue },
    )
    |> should.equal(Error(types.InvalidRequest("not admitted")))
    closed(fixture, 2) |> should.be_true
    converse_http.exchange_sync(exchange(fixture), "fixture", fn(_) {
      types.Continue
    })
    |> should.equal(Error(types.InvalidRequest("not admitted")))
    closed(fixture, 3) |> should.be_true
  })
  stats(fixture) |> should.equal(#(3, 0, 0))
  stop(fixture)
}

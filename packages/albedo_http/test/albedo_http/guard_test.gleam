//// These real loopback probes catch pre-write admission and pooled implicit
//// replay bugs. Daemon E2E cannot insert a trusted host callback between
//// socket acquisition and the first HTTP write.

import albedo_clock
import albedo_http
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree
import gleeunit/should

type Fixture

type Mode {
  KeepAlive
  DropSecond
}

@external(erlang, "albedo_http_guard_fixture", "start")
fn start(mode: Mode) -> Fixture

@external(erlang, "albedo_http_guard_fixture", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_http_guard_fixture", "stop")
fn stop(fixture: Fixture) -> Nil

@external(erlang, "albedo_http_guard_fixture", "connected")
fn connected(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_http_guard_fixture", "closed")
fn closed(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_http_guard_fixture", "requested")
fn requested(fixture: Fixture, count: Int) -> Bool

@external(erlang, "albedo_http_guard_fixture", "stats")
fn stats(fixture: Fixture) -> #(Int, Int, Int)

@external(erlang, "albedo_http_guard_fixture", "record")
fn record(event: String) -> Nil

@external(erlang, "albedo_http_guard_fixture", "events")
fn events() -> List(String)

@external(erlang, "albedo_http_guard_fixture", "raise_guard")
fn raise_guard() -> Result(Nil, String)

@external(erlang, "albedo_http_guard_fixture", "close_client_socket")
fn close_client_socket(fixture: Fixture) -> Result(Nil, String)

type Guard =
  fn() -> Result(Nil, String)

fn open(
  fixture: Fixture,
  guard: Option(Guard),
) -> Result(albedo_http.Connection, albedo_http.Error) {
  albedo_http.open(
    albedo_http.Options(..albedo_http.options(), guard:),
    url(fixture),
    [],
    string_tree.from_string("payload"),
    2000,
  )
}

fn get(
  fixture: Fixture,
  guard: Option(Guard),
) -> Result(BitArray, albedo_http.Error) {
  use connection <- result.try(open(fixture, guard))
  use <- albedo_http.with_connection(connection)
  let assert Ok(albedo_http.Headers(200, _, False)) =
    albedo_http.receive(connection)
  let assert Ok(albedo_http.Data(bytes, True)) = albedo_http.receive(connection)
  connected(fixture, 1) |> should.be_true
  Ok(bytes)
}

fn refuse(fixture: Fixture, count: Int, reason: String) -> Result(Nil, String) {
  connected(fixture, count) |> should.be_true
  Error(reason)
}

fn expect_refused(
  fixture: Fixture,
  guard: Guard,
  count: Int,
  reason: String,
) -> Nil {
  let assert Error(error) = open(fixture, Some(guard))
  error |> should.equal(albedo_http.RequestRefused(reason))
  closed(fixture, count) |> should.be_true
}

pub fn rejection_sees_connected_peer_and_writes_zero_bytes_test() -> Nil {
  let fixture = start(KeepAlive)
  expect_refused(
    fixture,
    fn() { refuse(fixture, 1, "not admitted") },
    1,
    "not admitted",
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  stop(fixture)
}

pub fn raised_guard_has_safe_constant_and_discards_socket_test() -> Nil {
  let fixture = start(KeepAlive)
  expect_refused(
    fixture,
    fn() {
      connected(fixture, 1) |> should.be_true
      raise_guard()
    },
    1,
    "request guard failed",
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  // A failed guard must not leak into the next unguarded request.
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  connected(fixture, 2) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stop(fixture)
}

pub fn next_logical_request_checks_new_guard_and_reuses_socket_test() -> Nil {
  let fixture = start(KeepAlive)
  get(
    fixture,
    Some(fn() {
      connected(fixture, 1) |> should.be_true
      record("first")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  get(
    fixture,
    Some(fn() {
      record("second")
      Ok(Nil)
    }),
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
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  let before = stats(fixture)
  expect_refused(
    fixture,
    fn() {
      record("rejected")
      refuse(fixture, 1, "expired")
    },
    1,
    "expired",
  )
  stats(fixture) |> should.equal(before)
  events() |> should.equal(["rejected"])
  stop(fixture)
}

pub fn guarded_cached_send_failure_has_no_fresh_fallback_test() -> Nil {
  let fixture = start(KeepAlive)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 1) |> should.be_true
  let before = stats(fixture)
  let assert Error(albedo_http.TransportError(_)) =
    open(
      fixture,
      Some(fn() {
        record("closed before write")
        close_client_socket(fixture)
      }),
    )
  closed(fixture, 1) |> should.be_true
  stats(fixture) |> should.equal(before)
  events() |> should.equal(["closed before write"])
  stop(fixture)
}

pub fn cached_close_before_response_never_replays_guarded_request_test() -> Nil {
  let fixture = start(DropSecond)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  let assert Ok(connection) =
    open(
      fixture,
      Some(fn() {
        record("once")
        Ok(Nil)
      }),
    )
  let response = albedo_http.receive(connection)
  albedo_http.close(connection)
  let assert Error(albedo_http.TransportError(_)) = response
  closed(fixture, 1) |> should.be_true
  stats(fixture).0 |> should.equal(1)
  stats(fixture).1 |> should.equal(2)
  events() |> should.equal(["once"])
  // A new logical call may connect afresh and run a new admission check.
  get(
    fixture,
    Some(fn() {
      connected(fixture, 2) |> should.be_true
      record("fresh logical call")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  events() |> should.equal(["fresh logical call"])
  requested(fixture, 3) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stop(fixture)
}

pub fn ordinary_cached_close_still_replays_on_fresh_connection_test() -> Nil {
  let fixture = start(DropSecond)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  requested(fixture, 3) |> should.be_true
  connected(fixture, 2) |> should.be_true
  stats(fixture).0 |> should.equal(2)
  stats(fixture).1 |> should.equal(3)
  stop(fixture)
}

pub fn expired_prewrite_authorization_refuses_without_shortening_timeout_test() -> Nil {
  let fixture = start(KeepAlive)
  let expires_at = albedo_clock.monotonic_ms() - 1
  expect_refused(
    fixture,
    fn() {
      connected(fixture, 1) |> should.be_true
      case albedo_clock.monotonic_ms() >= expires_at {
        True -> Error("authorization expired")
        False -> Ok(Nil)
      }
    },
    1,
    "authorization expired",
  )
  stats(fixture) |> should.equal(#(1, 0, 0))
  stop(fixture)
}

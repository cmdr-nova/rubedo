//// These real loopback probes catch pre-write admission and pooled implicit
//// replay bugs. Daemon E2E cannot insert a trusted host callback between
//// socket acquisition and the first HTTP write.

import albedo_clock
import albedo_http
import albedo_http/guard_fixture.{type Fixture, DropSecond, KeepAlive}
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree
import gleeunit/should

type Guard =
  fn() -> Result(Nil, String)

fn open(
  fixture: Fixture,
  guard: Option(Guard),
) -> Result(albedo_http.Connection, albedo_http.Error) {
  albedo_http.open(
    albedo_http.Options(..albedo_http.options(), guard:),
    guard_fixture.url(fixture),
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
  guard_fixture.connected(fixture, 1) |> should.be_true
  Ok(bytes)
}

fn refuse(fixture: Fixture, count: Int, reason: String) -> Result(Nil, String) {
  guard_fixture.connected(fixture, count) |> should.be_true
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
  guard_fixture.closed(fixture, count) |> should.be_true
}

pub fn rejection_sees_connected_peer_and_writes_zero_bytes_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  expect_refused(
    fixture,
    fn() { refuse(fixture, 1, "not admitted") },
    1,
    "not admitted",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  guard_fixture.stop(fixture)
}

pub fn raised_guard_has_safe_constant_and_discards_socket_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  expect_refused(
    fixture,
    fn() {
      guard_fixture.connected(fixture, 1) |> should.be_true
      guard_fixture.raise_guard()
    },
    1,
    "request guard failed",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  // A failed guard must not leak into the next unguarded request.
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  guard_fixture.connected(fixture, 2) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(2)
  guard_fixture.stop(fixture)
}

pub fn next_logical_request_checks_new_guard_and_reuses_socket_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(
    fixture,
    Some(fn() {
      guard_fixture.connected(fixture, 1) |> should.be_true
      guard_fixture.record(fixture, "first")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  get(
    fixture,
    Some(fn() {
      guard_fixture.record(fixture, "second")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 2) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(1)
  guard_fixture.stats(fixture).1 |> should.equal(2)
  guard_fixture.events(fixture) |> should.equal(["first", "second"])
  guard_fixture.stop(fixture)
}

pub fn cached_socket_rejection_has_no_fresh_fallback_or_http_write_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  let before = guard_fixture.stats(fixture)
  expect_refused(
    fixture,
    fn() {
      guard_fixture.record(fixture, "rejected")
      refuse(fixture, 1, "expired")
    },
    1,
    "expired",
  )
  guard_fixture.stats(fixture) |> should.equal(before)
  guard_fixture.events(fixture) |> should.equal(["rejected"])
  guard_fixture.stop(fixture)
}

pub fn guarded_cached_send_failure_has_no_fresh_fallback_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  guard_fixture.requested(fixture, 1) |> should.be_true
  let before = guard_fixture.stats(fixture)
  let assert Error(albedo_http.TransportError(_)) =
    open(
      fixture,
      Some(fn() {
        guard_fixture.record(fixture, "closed before write")
        guard_fixture.close_client_socket(fixture)
      }),
    )
  guard_fixture.closed(fixture, 1) |> should.be_true
  guard_fixture.stats(fixture) |> should.equal(before)
  guard_fixture.events(fixture) |> should.equal(["closed before write"])
  guard_fixture.stop(fixture)
}

pub fn cached_close_before_response_never_replays_guarded_request_test() -> Nil {
  let fixture = guard_fixture.start(DropSecond)
  get(fixture, None) |> should.equal(Ok(<<"ok">>))
  let assert Ok(connection) =
    open(
      fixture,
      Some(fn() {
        guard_fixture.record(fixture, "once")
        Ok(Nil)
      }),
    )
  let response = albedo_http.receive(connection)
  albedo_http.close(connection)
  let assert Error(albedo_http.TransportError(_)) = response
  guard_fixture.closed(fixture, 1) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(1)
  guard_fixture.stats(fixture).1 |> should.equal(2)
  guard_fixture.events(fixture) |> should.equal(["once"])
  // A new logical call may connect afresh and run a new admission check.
  get(
    fixture,
    Some(fn() {
      guard_fixture.connected(fixture, 2) |> should.be_true
      guard_fixture.record(fixture, "fresh logical call")
      Ok(Nil)
    }),
  )
  |> should.equal(Ok(<<"ok">>))
  guard_fixture.events(fixture) |> should.equal(["fresh logical call"])
  guard_fixture.requested(fixture, 3) |> should.be_true
  guard_fixture.stats(fixture).0 |> should.equal(2)
  guard_fixture.stop(fixture)
}

pub fn expired_prewrite_authorization_refuses_without_shortening_timeout_test() -> Nil {
  let fixture = guard_fixture.start(KeepAlive)
  let expires_at = albedo_clock.monotonic_ms() - 1
  expect_refused(
    fixture,
    fn() {
      guard_fixture.connected(fixture, 1) |> should.be_true
      case albedo_clock.monotonic_ms() >= expires_at {
        True -> Error("authorization expired")
        False -> Ok(Nil)
      }
    },
    1,
    "authorization expired",
  )
  guard_fixture.stats(fixture) |> should.equal(#(1, 0, 0))
  guard_fixture.stop(fixture)
}

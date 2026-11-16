//// A buffered request sends its body and reads the whole response whichever
//// path it takes: httpc on a direct route, or the streaming client when a
//// guard asks for one. These run against a loopback server.

import albedo_http
import albedo_http/buffered
import albedo_http/tls
import gleam/option.{None, Some}

type Fixture

type Mode {
  ContentLength
}

@external(erlang, "albedo_http_test_server", "start")
fn start(mode: Mode) -> Fixture

@external(erlang, "albedo_http_test_server", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_http_test_server", "await_body")
fn await_body(fixture: Fixture) -> BitArray

@external(erlang, "albedo_http_test_server", "stop")
fn stop(fixture: Fixture) -> Nil

/// Plain HTTP with no roots: a direct request still reads `trust`, which
/// OTP's store would answer only where the machine has one.
fn options() -> albedo_http.Options {
  albedo_http.Options(..albedo_http.options(), trust: tls.Roots(fn() { [] }))
}

pub fn direct_and_guarded_requests_send_and_read_whole_bodies_test() -> Nil {
  let direct = options()
  let guarded = albedo_http.Options(..options(), guard: Some(fn() { Ok(Nil) }))
  let check = fn(options) {
    let fixture = start(ContentLength)
    let assert Ok(buffered.Response(200, headers, body)) =
      buffered.send(
        options,
        "post",
        url(fixture),
        [#("x-probe", "1")],
        Some(buffered.Body("application/octet-stream", <<0, 255, 42>>)),
        buffered.Timeouts(3000, 3000),
        follow_redirects: True,
      )
    assert body == <<"hello world, all">>
    assert headers != []
    assert await_body(fixture) == <<0, 255, 42>>
    stop(fixture)
  }
  check(direct)
  check(guarded)
}

pub fn unsupported_methods_fail_before_connecting_test() -> Nil {
  assert !buffered.supported_method("BREW")
  assert buffered.supported_method("gEt")
  assert buffered.send(
      options(),
      "BREW",
      "http://invalid",
      [],
      None,
      buffered.Timeouts(1000, 1000),
      follow_redirects: True,
    )
    == Error(buffered.UnsupportedMethod)
}

pub fn a_refused_guard_is_a_stream_error_test() -> Nil {
  let fixture = start(ContentLength)
  let options =
    albedo_http.Options(..options(), guard: Some(fn() { Error("refused") }))
  let assert Error(
    buffered.Stream(albedo_http.RequestRefused("refused")) as error,
  ) =
    buffered.send(
      options,
      "GET",
      url(fixture),
      [],
      None,
      buffered.Timeouts(3000, 3000),
      follow_redirects: True,
    )
  assert buffered.describe(error) == "{request_refused,<<\"refused\">>}"
  stop(fixture)
}

//// A buffered request sends its body and reads the whole response whichever
//// path it takes: httpc on a direct route, or the streaming client when a
//// guard asks for one. These run against a loopback server.

import albedo_http
import albedo_http/buffered
import albedo_http/test_server.{ContentLength}
import albedo_http/tls
import gleam/option.{None, Some}
import gleam/uri

/// Plain HTTP with no roots: a direct request still reads `trust`, which
/// OTP's store would answer only where the machine has one.
fn options() -> albedo_http.Options {
  albedo_http.Options(..albedo_http.options(), trust: tls.Roots(fn() { [] }))
}

pub fn direct_and_guarded_requests_send_and_read_whole_bodies_test() -> Nil {
  let direct = options()
  let guarded = albedo_http.Options(..options(), guard: Some(fn() { Ok(Nil) }))
  let check = fn(options) {
    let fixture = test_server.start(ContentLength)
    let assert Ok(buffered.Response(200, headers, body)) =
      buffered.send(
        options,
        "post",
        test_server.url(fixture),
        [#("x-probe", "1")],
        Some(buffered.Body("application/octet-stream", <<0, 255, 42>>)),
        buffered.Timeouts(3000, 3000),
        follow_redirects: True,
      )
    assert body == <<"hello world, all">>
    assert headers != []
    assert test_server.await_body(fixture) == <<0, 255, 42>>
    test_server.stop(fixture)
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
  let fixture = test_server.start(ContentLength)
  let options =
    albedo_http.Options(..options(), guard: Some(fn() { Error("refused") }))
  let assert Error(
    buffered.Stream(albedo_http.RequestRefused("refused")) as error,
  ) =
    buffered.send(
      options,
      "GET",
      test_server.url(fixture),
      [],
      None,
      buffered.Timeouts(3000, 3000),
      follow_redirects: True,
    )
  assert buffered.describe(error) == "{request_refused,<<\"refused\">>}"
  test_server.stop(fixture)
}

pub fn catalog_redirects_cannot_downgrade_even_to_loopback_test() -> Nil {
  let assert Ok(origin) = uri.parse("https://catalog.example/models")
  assert buffered.redirect_target(origin, "http://127.0.0.1/models")
    == Error(Nil)
  let assert Ok(safe) = buffered.redirect_target(origin, "/next.json#ignored")
  assert uri.to_string(safe) == "https://catalog.example/next.json"
  Nil
}

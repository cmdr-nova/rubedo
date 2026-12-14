//// A buffered request sends its body and reads the whole response whichever
//// path it takes: httpc on a direct route, or the streaming client when a
//// guard asks for one. These run against a loopback server.

import albedo_http
import albedo_http/buffered
import albedo_http/loopback
import albedo_http/scripted
import albedo_http/test_server.{ContentLength}
import albedo_http/tls
import albedo_protect
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri

/// Plain HTTP with no roots: a direct request still reads `trust`, which
/// OTP's store would answer only where the machine has one.
fn options() -> albedo_http.Options {
  albedo_http.Options(..albedo_http.options(), trust: tls.Roots(fn() { [] }))
}

pub fn direct_and_guarded_requests_send_and_read_whole_bodies_test() -> Nil {
  let direct = options()
  let guarded = albedo_http.Options(..options(), guard: Some(fn(_) { Ok(Nil) }))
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
    albedo_http.Options(..options(), guard: Some(fn(_) { Error("refused") }))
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

fn guarded() -> albedo_http.Options {
  albedo_http.Options(..options(), guard: Some(fn(_) { Ok(Nil) }))
}

fn fresh(
  url: String,
  max_body: Int,
) -> Result(buffered.Response, buffered.Error) {
  buffered.send_fresh(guarded(), "GET", url, [], None, 5000, max_body)
}

/// A header the server sent that is not UTF-8, in a name or in a value
/// framing reads, makes the answer malformed: an error, never an exception
/// raised in the caller.
pub fn a_header_that_is_not_utf8_is_a_malformed_answer_test() -> Nil {
  let heads = [
    <<"HTTP/1.1 200 OK\r\nX-", 0xFF, ": 1\r\nContent-Length: 2\r\n\r\n{}">>,
    <<"HTTP/1.1 200 OK\r\nTransfer-Encoding: ", 0xFF, "\r\n\r\n{}">>,
    <<
      "HTTP/1.1 200 OK\r\nConnection: ",
      0xFF,
      "\r\nContent-Length: 2\r\n\r\n{}",
    >>,
    <<"HTTP/1.1 200 OK\r\nContent-Length: ", 0xFF, "\r\n\r\n{}">>,
  ]
  let outcomes =
    list.map(heads, fn(head) {
      let server =
        scripted.start(fn(_, socket) { scripted.reply(socket, head) })
      let outcome =
        albedo_protect.rescue(fn() { fresh(scripted.url(server, "/"), 1024) })
      scripted.stop(server)
      case outcome {
        Ok(Error(buffered.Stream(_))) -> True
        _ -> False
      }
    })
  assert outcomes == [True, True, True, True]
}

/// A bounded request stops at its bound: a longer Content-Length fails
/// before the body is read, and a body without one once the bytes read pass
/// the bound; the server cannot make the client read the rest.
pub fn a_fresh_request_reads_no_further_than_its_bound_test() -> Nil {
  let total = 20 * 1024 * 1024
  let check = fn(head, body) {
    let sent = process.new_subject()
    let server =
      scripted.start(fn(_, socket) {
        let _ = scripted.request(socket)
        let _ = loopback.send(socket, bit_array.from_string(head))
        process.send(sent, write(socket, body, 0))
      })
    let outcome = fresh(scripted.url(server, "/"), 1_048_576)
    let assert Ok(written) = process.receive(sent, 10_000)
    scripted.stop(server)
    outcome == Error(buffered.TooLarge) && written <= body && written < total
  }
  // The declared length alone fails it: no body follows to count.
  assert check(
    "HTTP/1.1 200 OK\r\nContent-Length: " <> int.to_string(total) <> "\r\n\r\n",
    0,
  )
  assert check("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", total)
}

/// Writes `left` bytes in chunks until the client stops reading, and returns
/// how many were written.
fn write(socket: loopback.Socket, left: Int, written: Int) -> Int {
  let chunk = 65_536
  case left > 0 {
    False -> written
    True ->
      case loopback.send(socket, <<0:size(chunk * 8)>>) {
        Ok(Nil) -> write(socket, left - chunk, written + chunk)
        Error(_) -> written
      }
  }
}

/// Each fresh request has a connection of its own that says it closes, so
/// bytes a server sends after an answer, or a kept socket it closed, never
/// reach the next request.
pub fn fresh_requests_never_share_a_connection_test() -> Nil {
  let kept =
    scripted.start(fn(_, socket) {
      scripted.reply(socket, <<
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
      >>)
      process.sleep(500)
    })
  let url = scripted.url(kept, "/")
  let assert Ok(buffered.Response(200, _, <<"ok">>)) = fresh(url, 1024)
  let assert Ok(buffered.Response(200, _, <<"ok">>)) = fresh(url, 1024)
  // Nor does a pooled request get a fresh request's socket.
  let assert Ok(buffered.Response(200, _, <<"ok">>)) =
    buffered.send(
      guarded(),
      "GET",
      url,
      [],
      None,
      buffered.Timeouts(5000, 5000),
      follow_redirects: False,
    )
  assert scripted.accepted(kept) == 3
  scripted.stop(kept)
  let heads = process.new_subject()
  let server =
    scripted.start(fn(_, socket) {
      process.send(heads, scripted.request(socket))
      let _ =
        loopback.send(socket, <<
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
        >>)
      process.sleep(30)
      let _ =
        loopback.send(socket, <<
          "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nforged",
        >>)
      Nil
    })
  let url = scripted.url(server, "/")
  let assert Ok(buffered.Response(200, _, <<"ok">>)) = fresh(url, 1024)
  process.sleep(100)
  let assert Ok(buffered.Response(200, _, <<"ok">>)) = fresh(url, 1024)
  let assert Ok(first) = process.receive(heads, 1000)
  let assert Ok(second) = process.receive(heads, 1000)
  assert scripted.accepted(server) == 2
  scripted.stop(server)
  assert list.all([first, second], string.contains(_, "connection: close\r\n"))
}

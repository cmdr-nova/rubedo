//// The SDK's HTTP request answers the response's status, headers and exact
//// bytes, sends a body with its content type, keeps the transport's own
//// failure detail, and refuses an unknown method before any transport. A
//// loopback server is the only way to see the bytes on both sides.

import albedo_http/buffered
import albedo_sdk/http
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http as gleam_http
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import mist

const fixture = <<0, 255, 42>>

/// A loopback server that answers 418 with `fixture` when the request
/// matches what `expect` wants, and 500 otherwise. Runs `run` with its URL.
fn with_endpoint(
  expect: fn(request.Request(BitArray)) -> Bool,
  run: fn(String) -> Nil,
) -> Nil {
  let ready = process.new_subject()
  let handler = fn(request) {
    case mist.read_body(request, 1024) {
      Ok(request) ->
        case expect(request) {
          True ->
            response.new(418)
            |> response.set_header("x-sdk-fixture", "present")
            |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(fixture)))
          False ->
            response.new(500) |> response.set_body(mist.Bytes(bytes_tree.new()))
        }
      Error(_) ->
        response.new(400) |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  }
  let assert Ok(started) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ready, port) })
    |> mist.start
  let assert Ok(port) = process.receive(ready, 5000)
  run("http://127.0.0.1:" <> string.inspect(port) <> "/sdk")
  process.unlink(started.pid)
  process.kill(started.pid)
}

fn timeouts() -> buffered.Timeouts {
  buffered.Timeouts(2000, 2000)
}

pub fn request_without_body_preserves_headers_status_and_bytes_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Get && request.body == <<>>
  })
  let assert Ok(answer) = http.request("gEt", url, [], None, timeouts())
  assert answer.status == 418
  assert answer.body == fixture
  assert list.any(answer.headers, fn(header) {
    string.lowercase(header.0) == "x-sdk-fixture" && header.1 == "present"
  })
}

pub fn request_with_body_sends_content_type_and_bytes_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Post
    && request.get_header(request, "content-type")
    == Ok("application/octet-stream")
    && request.body == fixture
  })
  let assert Ok(answer) =
    http.request(
      "POST",
      url,
      [],
      Some(buffered.Body("application/octet-stream", fixture)),
      timeouts(),
    )
  assert answer.status == 418
  assert answer.body == fixture
}

/// Nothing listens on port 1 of the loopback address.
pub fn connection_failure_retains_native_detail_test() -> Nil {
  let assert Error(detail) =
    http.request("gEt", "http://127.0.0.1:1/sdk", [], None, timeouts())
  assert string.contains(detail, "econnrefused")
}

pub fn unsupported_methods_fail_before_transport_test() -> Nil {
  assert http.request(
      "unrecognized-method",
      "http://invalid",
      [],
      None,
      timeouts(),
    )
    == Error("unsupported HTTP method")
}

pub fn post_form_uses_the_oauth_encoding_on_the_wire_test() -> Nil {
  use url <- with_endpoint(fn(request) {
    request.method == gleam_http.Post
    && request.get_header(request, "content-type")
    == Ok("application/x-www-form-urlencoded")
    && request.body == <<"key=a%26b%2Bc%3Dd%20e%2Ff":utf8>>
  })
  assert http.post_form(url, [], [#("key", "a&b+c=d e/f")], timeouts())
    == Ok(#(418, fixture))
}

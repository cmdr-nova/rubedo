//// Verification errors need escaped and malformed provider envelopes that a
//// model-turn E2E fixture cannot inject into the authenticated discovery flow.

import albedo_ext_antigravity/errors
import albedo_ext_antigravity/identity
import albedo_ext_antigravity/provision
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/string
import gleeunit/should

fn body(details: List(json.Json)) -> String {
  json.object([
    #("error", json.object([#("details", json.array(details, fn(x) { x }))])),
  ])
  |> json.to_string
}

fn required(url: json.Json) -> json.Json {
  json.object([
    #("reason", json.string("VALIDATION_REQUIRED")),
    #("metadata", json.object([#("validation_url", url)])),
  ])
}

pub fn escaped_verification_url_is_decoded_before_display_test() -> Nil {
  let response =
    "{\"error\":{\"details\":[{\"reason\":\"VALIDATION_REQUIRED\",\"metadata\":{\"validation_url\":\"https:\\/\\/example.com\\/verify?q=\\\"yes\\\"\"}}]}}"
  errors.verification_url(response)
  |> should.equal(Ok("https://example.com/verify?q=\"yes\""))
  discover(response)
  |> should.equal(Error(
    "Account verification required. Visit https://example.com/verify?q=\"yes\" to continue, then sign in again.",
  ))
}

pub fn verification_links_beyond_display_limit_survive_test() -> Nil {
  let response =
    body([
      json.object([#("reason", json.string(string.repeat("x", 3000)))]),
      required(json.string("https://example.com/verify")),
    ])
  discover(response)
  |> should.equal(Error(
    "Account verification required. Visit https://example.com/verify to continue, then sign in again.",
  ))
}

pub fn missing_empty_or_invalid_links_use_account_fallback_test() -> Nil {
  let responses = [
    body([json.object([#("reason", json.string("VALIDATION_REQUIRED"))])]),
    body([required(json.string(""))]),
    body([required(json.int(12))]),
  ]
  let assert [a, b, c] = responses
  for_fallback(a)
  for_fallback(b)
  for_fallback(c)
}

fn for_fallback(response: String) -> Nil {
  errors.verification_url(response) |> should.equal(Ok(""))
  discover(response)
  |> should.equal(Error(
    "Account verification required. Visit https://accounts.google.com to continue, then sign in again.",
  ))
}

pub fn later_usable_link_wins_over_missing_metadata_test() -> Nil {
  errors.verification_url(
    body([
      json.int(1),
      required(json.null()),
      required(json.string("https://example.com/verify")),
    ]),
  )
  |> should.equal(Ok("https://example.com/verify"))
}

pub fn malformed_and_unrelated_errors_keep_failure_format_test() -> Nil {
  let malformed = "invalid VALIDATION_REQUIRED"
  let unrelated = body([json.object([#("reason", json.string("OTHER"))])])
  errors.verification_url(malformed) |> should.equal(Error(Nil))
  errors.verification_url(unrelated) |> should.equal(Error(Nil))
  discover(malformed)
  |> should.equal(Error(
    "/v1internal:loadCodeAssist failed (403): " <> malformed,
  ))
  discover(unrelated)
  |> should.equal(Error(
    "/v1internal:loadCodeAssist failed (403): " <> unrelated,
  ))
}

/// Runs production discovery against a loopback peer that answers its one
/// request with 403 and `body`. The peer must finish normally.
fn discover(body: String) -> Result(String, String) {
  let assert Ok(listener) =
    tcp_listen(0, [Binary, Active(False), Packet(HttpBin), Ip(#(127, 0, 0, 1))])
  let assert Ok(#(_, port)) = sockname(listener)
  let server = process.spawn_unlinked(fn() { answer(listener, body) })
  let monitor = process.monitor(server)
  let base = "http://127.0.0.1:" <> int.to_string(port)
  use <- albedo_protect.finally(after: fn() {
    let _ = tcp_close(listener)
    let down =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
    case process.selector_receive(down, 6000) {
      Ok(process.ProcessDown(reason: process.Normal, ..)) -> Nil
      Ok(down) -> panic as { "error server failed: " <> string.inspect(down) }
      Error(Nil) -> {
        process.kill(server)
        panic as "error server stalled"
      }
    }
  })
  provision.discover(
    provision.Context(base, "test-token", "", identity.sign_in_user_agent()),
    fn(_) { Nil },
  )
}

fn answer(listener: Socket, body: String) -> Nil {
  let assert Ok(socket) = tcp_accept(listener, 5000)
  let assert Ok(_request) = tcp_recv(socket, 0, 5000)
  let length = content_length(socket, 0)
  assert inet_setopts(socket, [Packet(Raw)]) == ok()
  case length {
    0 -> Nil
    _ -> {
      let assert Ok(_) = tcp_recv(socket, length, 5000)
      Nil
    }
  }
  let body = bit_array.from_string(body)
  let response =
    bit_array.concat([
      <<"HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\n">>,
      <<"Connection: close\r\nContent-Length: ">>,
      <<int.to_string(bit_array.byte_size(body)):utf8, "\r\n\r\n">>,
      body,
    ])
  assert tcp_send(socket, response) == ok()
  assert tcp_close(socket) == ok()
}

/// Reads the request's headers and returns its `Content-Length`, or
/// `length` when it has none.
fn content_length(socket: Socket, length: Int) -> Int {
  let assert Ok(packet) = tcp_recv(socket, 0, 5000)
  let header = {
    use name <- decode.field(2, decode.dynamic)
    use value <- decode.field(4, decode.string)
    decode.success(#(name, value))
  }
  case packet == atom.to_dynamic(atom.create("http_eoh")) {
    True -> length
    False -> {
      let assert Ok(#(name, value)) = decode.run(packet, header)
      case name == atom.to_dynamic(atom.create("Content-Length")) {
        True -> {
          let assert Ok(length) = int.parse(value)
          content_length(socket, length)
        }
        False -> content_length(socket, length)
      }
    }
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

type Socket

type SocketOption {
  Binary
  Active(Bool)
  Packet(PacketType)
  Ip(#(Int, Int, Int, Int))
}

type PacketType {
  HttpBin
  Raw
}

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(SocketOption)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "sockname")
fn sockname(socket: Socket) -> Result(#(Dynamic, Int), Dynamic)

@external(erlang, "gen_tcp", "accept")
fn tcp_accept(listener: Socket, timeout_ms: Int) -> Result(Socket, Dynamic)

/// With `Packet(HttpBin)`, the next parsed request line, header or
/// `http_eoh`; with `Packet(Raw)`, bytes.
@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout_ms: Int,
) -> Result(Dynamic, Dynamic)

@external(erlang, "inet", "setopts")
fn inet_setopts(socket: Socket, options: List(SocketOption)) -> Dynamic

@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> Dynamic

/// Only a `TOS_VIOLATION` detail is a suspension, and only an https appeal link
/// is shown; the real report's body is driven end to end in antigravity_test.py.
pub fn suspension_needs_its_reason_and_an_https_appeal_test() -> Nil {
  let detail = fn(reason, appeal) {
    json.object([
      #("reason", json.string(reason)),
      #("metadata", json.object([#("appeal_url", json.string(appeal))])),
    ])
  }
  errors.suspension(body([detail("TOS_VIOLATION", "javascript:alert(1)")]))
  |> should.equal(Ok(errors.Suspension("", "")))
  errors.suspension(
    body([required(json.string("x")), detail("TOS_VIOLATION", "https://a.b")]),
  )
  |> should.equal(Ok(errors.Suspension("", "https://a.b")))
  errors.suspension(body([detail("PERMISSION_DENIED", "https://a.b")]))
  |> should.equal(Error(Nil))
  errors.suspension("TOS_VIOLATION") |> should.equal(Error(Nil))
}

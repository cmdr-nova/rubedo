//// The device flow reads several server dialects, GitHub's and RFC 8628's,
//// and an end-to-end provider shows only one at a time. A scripted `send`
//// plays each answer in order without a network or a real pause.

import albedo_oauth/device
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/list
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_pending_then_slowed_poll_ends_with_the_token_test() -> Nil {
  let #(flow, sent) =
    scripted([
      #(
        200,
        "{\"device_code\":\"dc\",\"user_code\":\"UC\",\"verification_uri\":\"/activate\",\"interval\":2}",
      ),
      #(400, "{\"error\":\"authorization_pending\"}"),
      #(200, "{\"error\":\"slow_down\",\"interval\":1}"),
      #(200, "{\"access_token\":\"tok\",\"scope\":\"read\"}"),
    ])
  let assert Ok(authorization) = device.authorize(flow)
  assert authorization.user_code == "UC"
  assert authorization.verification_url == "https://auth.example/activate"
  let waits = process.new_subject()
  let assert Ok(token) =
    device.await_token(flow, authorization, process.send(waits, _))
  let assert Ok(scope) = dict.get(token, "scope")
  assert decode.run(scope, decode.string) == Ok("read")
  assert drain(waits) == [2000, 2000, 7000]
  let assert [code, poll, ..] = drain(sent)
  assert code.path == "/base/device/code"
  assert request.get_header(code, "content-type") == Ok("application/json")
  assert request.get_header(code, "accept") == Ok("application/json")
  assert poll.body == <<"device_code=dc">>
}

pub fn refusals_and_errors_are_typed_test() -> Nil {
  let assert Error(device.Refused(device.CodeRequest, 500, <<"down">>)) =
    device.authorize(scripted([#(500, "down")]).0)
  let assert Error(device.Incomplete(device.CodeRequest)) =
    device.authorize(scripted([#(200, "{\"device_code\":\"dc\"}")]).0)
  let started = "{\"device_code\":\"dc\",\"user_code\":\"UC\"}"
  let finish = fn(answer) {
    let #(flow, _) = scripted([#(200, started), answer])
    let assert Ok(authorization) = device.authorize(flow)
    device.await_token(flow, authorization, fn(_) { Nil })
  }
  assert finish(#(400, "{\"error\":\"access_denied\"}")) == Error(device.Denied)
  assert finish(#(428, "{\"error\":\"expired_token\"}"))
    == Error(device.Expired)
  assert finish(#(400, "{\"error\":\"weird\"}"))
    == Error(device.Failed("weird"))
  assert finish(#(400, "{}"))
    == Error(device.Refused(device.TokenRequest, 400, <<"{}">>))
  assert finish(#(200, "{}")) == Error(device.Incomplete(device.TokenRequest))
  let unreachable = device.Flow(..scripted([]).0, send: fn(_) { Error(Nil) })
  assert device.authorize(unreachable)
    == Error(device.Unreachable("auth.example"))
}

/// A flow against https://auth.example/base/ whose `send` answers `answers`
/// in order and records each request it was given.
fn scripted(
  answers: List(#(Int, String)),
) -> #(device.Flow, Subject(Request(BitArray))) {
  let sent = process.new_subject()
  let queue = process.new_subject()
  list.each(answers, process.send(queue, _))
  let flow =
    device.Flow(
      server: "https://auth.example/base/",
      code_path: "/device/code",
      token_path: "/token",
      code_body: #("application/json", "{}"),
      token_body: fn(code) {
        #("application/x-www-form-urlencoded", "device_code=" <> code)
      },
      headers: [#("Accept", "application/json")],
      send: fn(request) -> Result(Response(BitArray), Nil) {
        process.send(sent, request)
        case process.receive(queue, 0) {
          Ok(#(status, body)) ->
            Ok(response.new(status) |> response.set_body(<<body:utf8>>))
          Error(Nil) -> Error(Nil)
        }
      },
    )
  #(flow, sent)
}

fn drain(subject: Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> [value, ..drain(subject)]
    Error(Nil) -> []
  }
}

//// Where the loopback listener accepts a browser's redirect. The defect: a
//// `localhost` redirect served on 127.0.0.1 alone, so a browser that resolves
//// `localhost` to ::1 and does not fall back never delivers the callback,
//// and the sign-in waits out its timeout. A redirect naming 127.0.0.1 must
//// not open ::1, where another program may hold the port.

import albedo_oauth/listener
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/string

const v4 = #(127, 0, 0, 1)

const v6 = #(0, 0, 0, 0, 0, 0, 0, 1)

pub fn a_localhost_redirect_reaches_the_flow_on_either_loopback_test() -> Nil {
  case has_ipv6_loopback() {
    False -> Nil
    True -> {
      let callbacks = process.new_subject()
      let assert Ok(open) =
        listener.listen(
          host: "localhost",
          port: 0,
          fixed: False,
          path: "/cb",
          pages: pages(),
          callbacks:,
        )
      let port = listener.port(open)
      assert callback(to_dynamic(v4), port, "four") == Ok(Nil)
      assert process.receive(callbacks, 10_000)
        == Ok(dict.from_list([#("code", "four"), #("state", "s")]))
      assert callback(to_dynamic(v6), port, "six") == Ok(Nil)
      assert process.receive(callbacks, 10_000)
        == Ok(dict.from_list([#("code", "six"), #("state", "s")]))
      listener.close(open)
    }
  }
}

pub fn a_numeric_redirect_is_served_on_its_address_alone_test() -> Nil {
  let callbacks = process.new_subject()
  let assert Ok(open) =
    listener.listen(
      host: "127.0.0.1",
      port: 0,
      fixed: False,
      path: "/cb",
      pages: pages(),
      callbacks:,
    )
  let port = listener.port(open)
  assert callback(to_dynamic(v4), port, "four") == Ok(Nil)
  assert process.receive(callbacks, 10_000)
    == Ok(dict.from_list([#("code", "four"), #("state", "s")]))
  case has_ipv6_loopback() {
    True -> {
      assert callback(to_dynamic(v6), port, "six") == Error(Nil)
    }
    False -> Nil
  }
  listener.close(open)
}

fn pages() -> listener.Pages {
  listener.Pages(
    title: "Sign-in",
    completed: listener.Text("Done."),
    failed: listener.Text("Failed."),
  )
}

pub fn an_html_page_is_served_as_given_test() -> Nil {
  let callbacks = process.new_subject()
  let doc = "<!doctype html><title>ok</title><canvas></canvas>"
  let assert Ok(open) =
    listener.listen(
      host: "127.0.0.1",
      port: 0,
      fixed: False,
      path: "/cb",
      pages: listener.Pages(
        title: "Sign-in",
        completed: listener.Html(doc),
        failed: listener.Text("Failed."),
      ),
      callbacks:,
    )
  let assert Ok(response) =
    callback_body(to_dynamic(v4), listener.port(open), "code=ok")
  assert response == doc
  listener.close(open)
}

fn callback(address: Dynamic, port: Int, code: String) -> Result(Nil, Nil) {
  case callback_body(address, port, "code=" <> code <> "&state=s") {
    Ok(_) -> Ok(Nil)
    Error(_) -> Error(Nil)
  }
}

/// Deliver a redirect to `address`, as a browser would, and return its body.
fn callback_body(
  address: Dynamic,
  port: Int,
  query: String,
) -> Result(String, Nil) {
  case connect(address, port, options(), 10_000) {
    Error(_) -> Error(Nil)
    Ok(socket) -> {
      let _ =
        send(
          socket,
          "GET /cb?" <> query <> " HTTP/1.1\r\nHost: localhost\r\n\r\n",
        )
      let read = recv(socket, 0, 10_000)
      let _ = close(socket)
      case read {
        Ok(bytes) ->
          case bit_array.to_string(bytes) {
            Ok(raw) ->
              case string.split_once(raw, "\r\n\r\n") {
                Ok(#(_, body)) -> Ok(body)
                Error(Nil) -> Error(Nil)
              }
            Error(Nil) -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    }
  }
}

fn options() -> List(Dynamic) {
  [
    atom.to_dynamic(atom.create("binary")),
    to_dynamic(#(atom.create("active"), False)),
  ]
}

/// Whether this machine can listen on ::1 at all; some CI sandboxes cannot.
fn has_ipv6_loopback() -> Bool {
  case
    listen(0, [
      atom.to_dynamic(atom.create("inet6")),
      to_dynamic(#(atom.create("ip"), v6)),
    ])
  {
    Ok(socket) -> {
      let _ = close(socket)
      True
    }
    Error(_) -> False
  }
}

type Socket

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gen_tcp", "listen")
fn listen(port: Int, options: List(Dynamic)) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "connect")
fn connect(
  address: Dynamic,
  port: Int,
  options: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn send(socket: Socket, data: String) -> Dynamic

@external(erlang, "gen_tcp", "recv")
fn recv(socket: Socket, length: Int, timeout: Int) -> Result(BitArray, Dynamic)

@external(erlang, "gen_tcp", "close")
fn close(socket: Socket) -> Dynamic

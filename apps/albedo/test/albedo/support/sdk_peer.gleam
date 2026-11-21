//// Loopback HTTP peers for provider SDK tests: one that answers fixed
//// responses by path, and one that resets every connection. Each peer and
//// its listener end, and any environment it changed is restored, however
//// the body ends.

import albedo/support/tcp
import albedo_env
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Runs `body` with the base URL of a peer that answers each request whose
/// path matches a `#(path, status, body)` reply, and closes each connection
/// after one response. `environment` names the variable set to the base URL
/// while `body` runs. A request for an unknown path ends the peer.
pub fn with_responses(
  environment: String,
  replies: List(#(String, Int, String)),
  body: fn(String) -> a,
) -> a {
  let listener = listen()
  let url = url(listener)
  let base = string.drop_end(url, 4)
  let previous = albedo_env.lookup(environment)
  let server = process.spawn_unlinked(fn() { respond(listener, replies) })
  albedo_protect.finally(
    run: fn() {
      albedo_env.set(environment, base)
      body(base)
    },
    after: fn() {
      case previous {
        None -> albedo_env.unset(environment)
        Some(value) -> albedo_env.set(environment, value)
      }
      end(listener, server)
    },
  )
}

/// Runs `run` with a URL whose peer accepts each connection, reads what
/// arrives, and resets it.
pub fn with_unreachable(run: fn(String) -> a) -> a {
  let listener = listen()
  let server = process.spawn_unlinked(fn() { reset_connections(listener) })
  albedo_protect.finally(run: fn() { run(url(listener)) }, after: fn() {
    end(listener, server)
  })
}

fn listen() -> tcp.Socket {
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  listener
}

fn url(listener: tcp.Socket) -> String {
  "http://127.0.0.1:" <> int.to_string(tcp.port(listener)) <> "/sdk"
}

/// Closes the listener and waits for the peer to die.
fn end(listener: tcp.Socket, server: Pid) -> Nil {
  let monitor = process.monitor(server)
  tcp.close(listener)
  process.kill(server)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive_forever
  Nil
}

fn reset_connections(listener: tcp.Socket) -> Nil {
  case tcp.accept(listener) {
    Ok(socket) -> {
      let _ = tcp.recv_packet(socket, 0, 10_000)
      tcp.setopts(socket, [tcp.Linger(#(True, 0))])
      tcp.close(socket)
      reset_connections(listener)
    }
    Error(_) -> Nil
  }
}

fn respond(listener: tcp.Socket, replies: List(#(String, Int, String))) -> Nil {
  case tcp.accept(listener) {
    Ok(socket) -> {
      albedo_protect.finally(run: fn() { answer(socket, replies) }, after: fn() {
        tcp.close(socket)
      })
      respond(listener, replies)
    }
    Error(_) -> Nil
  }
}

fn answer(socket: tcp.Socket, replies: List(#(String, Int, String))) -> Nil {
  // `{http_request, Method, {abs_path, Path}, Version}`
  let assert Ok(request) = tcp.recv_packet(socket, 0, 10_000)
  let assert Ok(path) = decode.run(request, decode.at([2, 1], decode.string))
  skip_headers(socket)
  let assert Ok(#(_, status, body)) =
    list.find(replies, fn(reply) { reply.0 == path })
  let body = bit_array.from_string(body)
  let _ =
    tcp.send(
      socket,
      bit_array.concat([
        <<"HTTP/1.1 ", int.to_string(status):utf8, " Fixture\r\n">>,
        <<"Content-Length: ", int.to_string(bit_array.byte_size(body)):utf8>>,
        <<"\r\nConnection: close\r\n\r\n">>,
        body,
      ]),
    )
  Nil
}

fn skip_headers(socket: tcp.Socket) -> Nil {
  let assert Ok(packet) = tcp.recv_packet(socket, 0, 10_000)
  case packet == end_of_headers() {
    True -> Nil
    False -> skip_headers(socket)
  }
}

fn end_of_headers() -> Dynamic {
  atom.to_dynamic(atom.create("http_eoh"))
}

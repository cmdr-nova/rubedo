//// A loopback server whose connections a test answers byte by byte, for
//// answers a well-behaved server never sends, and a SOCKS5 proxy that
//// reports the address each tunnel asked for.

import albedo_http/loopback.{type Socket}
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/string

pub opaque type Server {
  Server(port: Int, accepted: Subject(Int), listener: Socket)
}

/// Listen on 127.0.0.1 and run `answer` on each connection in turn, with
/// its number from 1. The connection closes when `answer` returns.
pub fn start(answer: fn(Int, Socket) -> Nil) -> Server {
  let assert Ok(listener) =
    loopback.listen(0, [
      loopback.Binary,
      loopback.Active(False),
      loopback.Reuseaddr(True),
      loopback.Ip(loopback.v4()),
    ])
  let accepted = process.new_subject()
  process.spawn(fn() { serve(listener, answer, accepted, 1) })
  Server(loopback.port(listener), accepted, listener)
}

fn serve(
  listener: Socket,
  answer: fn(Int, Socket) -> Nil,
  accepted: Subject(Int),
  count: Int,
) -> Nil {
  case loopback.accept(listener) {
    Ok(socket) -> {
      process.send(accepted, count)
      answer(count, socket)
      let _ = loopback.close(socket)
      serve(listener, answer, accepted, count + 1)
    }
    Error(_) -> Nil
  }
}

pub fn port(server: Server) -> Int {
  server.port
}

/// `path` on the server, over plain HTTP.
pub fn url(server: Server, path: String) -> String {
  "http://127.0.0.1:" <> int.to_string(server.port) <> path
}

/// How many connections the server has accepted so far. Call it from the
/// process that started the server.
pub fn accepted(server: Server) -> Int {
  count_accepted(server.accepted, 0)
}

fn count_accepted(accepted: Subject(Int), seen: Int) -> Int {
  case process.receive(accepted, 50) {
    Ok(count) -> count_accepted(accepted, int.max(seen, count))
    Error(Nil) -> seen
  }
}

pub fn stop(server: Server) -> Nil {
  let _ = loopback.close(server.listener)
  Nil
}

/// The request head on `socket`, read up to its blank line, or what came
/// before the client stopped sending.
pub fn request(socket: Socket) -> String {
  read_head(socket, <<>>)
}

fn read_head(socket: Socket, buffer: BitArray) -> String {
  let text = bit_array.to_string(buffer) |> result_or("")
  case string.contains(text, "\r\n\r\n") {
    True -> text
    False ->
      case loopback.recv(socket, 0, 5000) {
        Ok(bytes) -> read_head(socket, <<buffer:bits, bytes:bits>>)
        Error(_) -> text
      }
  }
}

fn result_or(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

/// Read the request on `socket` and write `bytes` back.
pub fn reply(socket: Socket, bytes: BitArray) -> Nil {
  let _ = request(socket)
  let _ = loopback.send(socket, bytes)
  Nil
}

/// A SOCKS5 proxy on 127.0.0.1 that tunnels nowhere: it tells `asked` the
/// address type and address of each CONNECT (1 with four bytes, 4 with
/// sixteen, 3 with a name), then answers success and runs `answer` on the
/// tunnel as if it were the destination.
pub fn socks5(
  asked: Subject(#(Int, BitArray)),
  answer: fn(Int, Socket) -> Nil,
) -> Server {
  start(fn(count, socket) {
    let assert Ok(<<5, 1, 0>>) = loopback.recv(socket, 3, 5000)
    let assert Ok(Nil) = loopback.send(socket, <<5, 0>>)
    let assert Ok(<<5, 1, 0, kind>>) = loopback.recv(socket, 4, 5000)
    let size = case kind {
      1 -> 4
      4 -> 16
      _ -> {
        let assert Ok(<<length>>) = loopback.recv(socket, 1, 5000)
        length
      }
    }
    let assert Ok(target) = loopback.recv(socket, size, 5000)
    let assert Ok(_port) = loopback.recv(socket, 2, 5000)
    process.send(asked, #(kind, target))
    let assert Ok(Nil) =
      loopback.send(socket, <<5, 0, 0, 1, 127, 0, 0, 1, 0, 0>>)
    answer(count, socket)
  })
}

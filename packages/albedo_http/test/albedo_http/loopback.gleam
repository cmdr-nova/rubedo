//// Typed calls into OTP's `gen_tcp` and `inet` for this package's loopback
//// test peers. Errors stay as OTP's untyped reasons.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Pid}

/// A `gen_tcp` socket, which is a port.
pub type Socket =
  Port

/// The `gen_tcp` and `inet` options the peers use, each encoding as the OTP
/// tuple or atom of the same name.
pub type Option {
  Binary
  Active(Bool)
  Reuseaddr(Bool)
  Ip(Dynamic)
  Packet(Packet)
  Inet
  Inet6
  Ipv6V6only(Bool)
  Nodelay(Bool)
}

pub type Packet {
  Raw
}

/// The IPv4 loopback address.
pub fn v4() -> Dynamic {
  dynamic_of(#(127, 0, 0, 1))
}

/// The IPv6 loopback address.
pub fn v6() -> Dynamic {
  dynamic_of(#(0, 0, 0, 0, 0, 0, 0, 1))
}

@external(erlang, "gen_tcp", "listen")
pub fn listen(port: Int, options: List(Option)) -> Result(Socket, Dynamic)

/// The port a socket is bound to.
pub fn port(socket: Socket) -> Int {
  let assert Ok(port) = inet_port(socket)
  port
}

@external(erlang, "inet", "port")
fn inet_port(socket: Socket) -> Result(Int, Dynamic)

@external(erlang, "gen_tcp", "accept")
pub fn accept(listener: Socket) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "accept")
pub fn accept_within(
  listener: Socket,
  timeout_ms: Int,
) -> Result(Socket, Dynamic)

/// The next bytes, at most `length` of them, or any when it is 0.
@external(erlang, "gen_tcp", "recv")
pub fn recv(
  socket: Socket,
  length: Int,
  timeout_ms: Int,
) -> Result(BitArray, Dynamic)

pub fn send(socket: Socket, bytes: BitArray) -> Result(Nil, Dynamic) {
  ok_or_error(gen_tcp_send(socket, bytes))
}

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, bytes: BitArray) -> Dynamic

pub fn controlling_process(socket: Socket, pid: Pid) -> Result(Nil, Dynamic) {
  ok_or_error(gen_tcp_controlling_process(socket, pid))
}

@external(erlang, "gen_tcp", "controlling_process")
fn gen_tcp_controlling_process(socket: Socket, pid: Pid) -> Dynamic

@external(erlang, "inet", "setopts")
pub fn setopts(socket: Socket, options: List(Option)) -> Dynamic

@external(erlang, "gen_tcp", "close")
pub fn close(socket: Socket) -> Dynamic

/// OTP's bare `ok`, or `{error, Reason}` as the reason.
pub fn ok_or_error(answer: Dynamic) -> Result(Nil, Dynamic) {
  case answer == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> Error(answer)
  }
}

/// The reason `gen_tcp` gives when a wait ran out.
pub fn timeout() -> Dynamic {
  atom.to_dynamic(atom.create("timeout"))
}

/// The reason `gen_tcp` gives for a closed socket.
pub fn closed() -> Dynamic {
  atom.to_dynamic(atom.create("closed"))
}

@external(erlang, "gleam_stdlib", "identity")
pub fn dynamic_of(value: a) -> Dynamic

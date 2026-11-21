//// Typed calls into OTP's `gen_tcp` and `inet` for loopback test peers.
//// Errors stay as OTP's untyped reasons; a peer that fails ends.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}

pub type Socket

/// The `gen_tcp` and `inet` options the test peers use, each encoding as
/// the OTP tuple or atom of the same name.
pub type Option {
  Binary
  Active(Bool)
  Reuseaddr(Bool)
  Ip(#(Int, Int, Int, Int))
  Packet(Packet)
  Linger(#(Bool, Int))
  Nodelay(Bool)
  /// A Unix domain socket, given with `Ifaddr`.
  Local
  /// `{ifaddr, {local, Path}}`: the socket file a `Local` socket listens at.
  Ifaddr(#(atom.Atom, String))
}

/// The `Ifaddr` of a Unix domain socket at `path`.
pub fn local_path(path: String) -> Option {
  Ifaddr(#(atom.create("local"), path))
}

pub type Packet {
  /// Each `recv` returns one parsed request line, header, or `http_eoh`.
  HttpBin
  /// Each `recv` returns bytes.
  Raw
  /// Each `recv` returns one line, with its newline.
  Line
}

/// The loopback address.
pub const loopback = #(127, 0, 0, 1)

@external(erlang, "gen_tcp", "listen")
pub fn listen(port: Int, options: List(Option)) -> Result(Socket, Dynamic)

/// The port a socket is bound to.
pub fn port(socket: Socket) -> Int {
  let assert Ok(#(_, port)) = sockname(socket)
  port
}

@external(erlang, "inet", "sockname")
fn sockname(socket: Socket) -> Result(#(Dynamic, Int), Dynamic)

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

/// The next parsed packet on a socket with a `Packet` option.
@external(erlang, "gen_tcp", "recv")
pub fn recv_packet(
  socket: Socket,
  length: Int,
  timeout_ms: Int,
) -> Result(Dynamic, Dynamic)

pub fn send(socket: Socket, bytes: BitArray) -> Result(Nil, Dynamic) {
  ok_or_error(gen_tcp_send(socket, bytes))
}

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, bytes: BitArray) -> Dynamic

@external(erlang, "inet", "setopts")
pub fn setopts(socket: Socket, options: List(Option)) -> Dynamic

pub fn controlling_process(socket: Socket, pid: Pid) -> Result(Nil, Dynamic) {
  ok_or_error(gen_tcp_controlling_process(socket, pid))
}

@external(erlang, "gen_tcp", "controlling_process")
fn gen_tcp_controlling_process(socket: Socket, pid: Pid) -> Dynamic

/// OTP's bare `ok`, or `{error, Reason}` as the reason.
fn ok_or_error(answer: Dynamic) -> Result(Nil, Dynamic) {
  case answer == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> Error(answer)
  }
}

@external(erlang, "gen_tcp", "close")
pub fn close(socket: Socket) -> Dynamic

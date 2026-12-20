//// Calls the streaming transport and its connection pool make on a connected
//// socket, through gen_tcp, inet and ssl, and the per-socket receive in
//// `albedo_http_ffi.erl`. The process that owns a socket receives its
//// messages. `active` sockets send
//// them until the given count, then go passive and say so.

import albedo_http/address.{type Address}
import albedo_http/connect.{type Transport}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option}
import gleam/result
import gleam/string_tree.{type StringTree}

/// A `gen_tcp` port or an `ssl` socket, as `Transport` says.
pub type Socket

/// The next message a socket sent its owner.
pub type Event {
  Bytes(BitArray)
  /// The socket used up its active count and stopped sending.
  Passive
  Closed
  SocketError(reason: Dynamic)
  /// Nothing arrived within the wait.
  Timeout
}

type SocketOption {
  Active(mode: Dynamic)
}

/// Waits at most `wait` ms, or forever for `None`, for the socket's next
/// message, leaving every other message in the mailbox.
@external(erlang, "albedo_http_ffi", "await")
pub fn await(transport: Transport, socket: Socket, wait: Option(Int)) -> Event

pub fn send(
  transport: Transport,
  socket: Socket,
  data: StringTree,
) -> Result(Nil, Dynamic) {
  case transport {
    connect.Tcp -> gen_tcp_send(socket, data)
    connect.Tls -> ssl_send(socket, data)
  }
  |> answer
}

/// Holds the socket's bytes for `hold` ms, then answers what came: the data
/// it already sent, then what it holds. The socket is left delivering up to
/// `count` messages again; a close or error stays queued for `await`.
@external(erlang, "albedo_http_ffi", "gather")
pub fn gather(
  transport: Transport,
  socket: Socket,
  hold: Int,
  count: Int,
) -> BitArray

/// Delivers up to `count` messages before the socket goes passive.
pub fn active(
  transport: Transport,
  socket: Socket,
  count: Int,
) -> Result(Nil, Dynamic) {
  setopts(transport, socket, [Active(dynamic.int(count))])
}

/// Delivers one message, then stops.
pub fn active_once(
  transport: Transport,
  socket: Socket,
) -> Result(Nil, Dynamic) {
  setopts(transport, socket, [Active(atom.to_dynamic(atom.create("once")))])
}

/// Delivers nothing until the next `active` call.
pub fn passive(transport: Transport, socket: Socket) -> Result(Nil, Dynamic) {
  setopts(transport, socket, [Active(dynamic.bool(False))])
}

/// Hands the socket and its future messages to `owner`.
pub fn give(
  transport: Transport,
  socket: Socket,
  owner: Pid,
) -> Result(Nil, Dynamic) {
  case transport {
    connect.Tcp -> gen_tcp_controlling_process(socket, owner)
    connect.Tls -> ssl_controlling_process(socket, owner)
  }
  |> answer
}

/// The IP address the socket is connected to.
pub fn peer(transport: Transport, socket: Socket) -> Result(Address, Nil) {
  case transport {
    connect.Tcp -> inet_peername(socket)
    connect.Tls -> ssl_peername(socket)
  }
  |> result.replace_error(Nil)
  |> result.try(fn(peer) {
    decode.run(peer, decode.at([0], decode.dynamic))
    |> result.replace_error(Nil)
    |> result.try(address.from_tuple)
  })
}

pub fn close(transport: Transport, socket: Socket) -> Nil {
  let _closed = case transport {
    connect.Tcp -> gen_tcp_close(socket)
    connect.Tls -> ssl_close(socket)
  }
  Nil
}

/// Closes the socket and drops the messages it already sent.
pub fn discard(transport: Transport, socket: Socket) -> Nil {
  close(transport, socket)
  drop_messages(transport, socket)
}

fn drop_messages(transport: Transport, socket: Socket) -> Nil {
  case await(transport, socket, option.Some(0)) {
    Timeout -> Nil
    _ -> drop_messages(transport, socket)
  }
}

fn setopts(
  transport: Transport,
  socket: Socket,
  options: List(SocketOption),
) -> Result(Nil, Dynamic) {
  case transport {
    connect.Tcp -> inet_setopts(socket, options)
    connect.Tls -> ssl_setopts(socket, options)
  }
  |> answer
}

/// `ok` or `{error, Reason}` as a result.
fn answer(outcome: Dynamic) -> Result(Nil, Dynamic) {
  use <- bool.guard(
    when: outcome == atom.to_dynamic(atom.create("ok")),
    return: Ok(Nil),
  )
  decode.run(outcome, decode.at([1], decode.dynamic))
  |> result.unwrap(outcome)
  |> Error
}

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, data: StringTree) -> Dynamic

@external(erlang, "ssl", "send")
fn ssl_send(socket: Socket, data: StringTree) -> Dynamic

@external(erlang, "inet", "setopts")
fn inet_setopts(socket: Socket, options: List(SocketOption)) -> Dynamic

@external(erlang, "ssl", "setopts")
fn ssl_setopts(socket: Socket, options: List(SocketOption)) -> Dynamic

@external(erlang, "gen_tcp", "controlling_process")
fn gen_tcp_controlling_process(socket: Socket, owner: Pid) -> Dynamic

@external(erlang, "ssl", "controlling_process")
fn ssl_controlling_process(socket: Socket, owner: Pid) -> Dynamic

@external(erlang, "inet", "peername")
fn inet_peername(socket: Socket) -> Result(Dynamic, Dynamic)

@external(erlang, "ssl", "peername")
fn ssl_peername(socket: Socket) -> Result(Dynamic, Dynamic)

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

@external(erlang, "ssl", "close")
fn ssl_close(socket: Socket) -> Dynamic

//// Calls the streaming transport and its connection pool make on a connected
//// socket, through the native bindings in `albedo_openai_transport.erl`. The
//// process that owns a socket receives its messages. `active` sockets send
//// them until the given count, then go passive and say so.

import albedo/openai_api/connect.{type Transport}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option}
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

type Mode {
  Once
}

/// Waits at most `wait` ms, or forever for `None`, for the socket's next
/// message, leaving every other message in the mailbox.
@external(erlang, "albedo_openai_transport", "await")
pub fn await(transport: Transport, socket: Socket, wait: Option(Int)) -> Event

@external(erlang, "albedo_openai_transport", "send")
pub fn send(
  transport: Transport,
  socket: Socket,
  data: StringTree,
) -> Result(Nil, Dynamic)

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
  setopts(transport, socket, [Active(coerce(Once))])
}

/// Delivers nothing until the next `active` call.
pub fn passive(transport: Transport, socket: Socket) -> Result(Nil, Dynamic) {
  setopts(transport, socket, [Active(dynamic.bool(False))])
}

/// Hands the socket and its future messages to `owner`.
@external(erlang, "albedo_openai_transport", "controlling_process")
pub fn give(
  transport: Transport,
  socket: Socket,
  owner: Pid,
) -> Result(Nil, Dynamic)

@external(erlang, "albedo_openai_transport", "close_socket")
pub fn close(transport: Transport, socket: Socket) -> Nil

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

@external(erlang, "albedo_openai_transport", "setopts")
fn setopts(
  transport: Transport,
  socket: Socket,
  options: List(SocketOption),
) -> Result(Nil, Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

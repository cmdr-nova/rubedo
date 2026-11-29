//// One connected unix stream socket, read by the process that opened it. A
//// socket in active mode sends its owner `{tcp, Socket, Data}`,
//// `{tcp_closed, Socket}`, and `{tcp_error, Socket, Reason}`; the selector
//// here takes this socket's own messages, so a caller's other mail stays in
//// its mailbox.
////
//// Callers own the socket, its path and framing, and what each outcome
//// means.

import albedo_protect
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Selector}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A connected socket, which the process that opened it reads.
pub type Socket

/// A `gen_tcp:connect` option, spelled as the Erlang term it encodes.
pub type Setting {
  /// `local`: the address is `{local, Path}`.
  Local
  /// `binary`.
  Binary
  /// `{packet, line}`: each message is one line with its newline, or the part
  /// of a line that ends at the buffer limit.
  Lines
  /// `{active, on}`.
  Active(Bool)
  /// `{buffer, Bytes}`: the read buffer, and with `Lines` the size at which a
  /// longer line arrives in parts.
  Buffer(Int)
}

/// Connects to the socket at `path`, waiting at most `timeout` milliseconds
/// when given one. The error names why, as `gen_tcp` does (`enoent`,
/// `econnrefused`, ...).
pub fn connect(
  path: String,
  settings: List(Setting),
  timeout: Option(Int),
) -> Result(Socket, String) {
  let address = #(atom.create("local"), path)
  let settings = list.map(settings, encoding)
  let answer =
    albedo_protect.rescue(fn() {
      case timeout {
        Some(ms) -> connect_within(address, 0, settings, ms)
        None -> connect_to(address, 0, settings)
      }
    })
  case answer {
    Ok(Ok(socket)) -> Ok(socket)
    Ok(Error(reason)) -> Error(albedo_protect.describe(reason))
    Error(crash) -> Error(albedo_protect.describe(crash.reason))
  }
}

fn encoding(setting: Setting) -> Dynamic {
  case setting {
    Local -> atom.to_dynamic(atom.create("local"))
    Binary -> atom.to_dynamic(atom.create("binary"))
    Lines ->
      pair(#(atom.create("packet"), atom.to_dynamic(atom.create("line"))))
    Active(on) -> pair(#(atom.create("active"), dynamic.bool(on)))
    Buffer(bytes) -> pair(#(atom.create("buffer"), dynamic.int(bytes)))
  }
}

/// What one connected socket reports.
pub type Event {
  /// `{tcp, Socket, Data}`: a line, or the part of one that ended at the
  /// buffer limit.
  Received(BitArray)
  /// `{tcp_closed, Socket}`, or `{tcp_error, Socket, Reason}`: the peer
  /// closed the connection, or it failed.
  Hangup
  /// A message of another socket.
  Elsewhere
}

/// Adds `socket`'s messages to `selector`, mapped by `mapping`. Messages of
/// another socket are `Elsewhere`.
pub fn select(
  selector: Selector(a),
  socket: Socket,
  mapping: fn(Event) -> a,
) -> Selector(a) {
  let ours = fn(message: Dynamic) {
    decode.run(message, decode.at([1], decode.dynamic)) == Ok(identity(socket))
  }
  selector
  |> process.select_record(
    tag: atom.create("tcp"),
    fields: 2,
    mapping: fn(message) {
      case
        ours(message),
        decode.run(message, decode.at([2], decode.bit_array))
      {
        True, Ok(bytes) -> mapping(Received(bytes))
        _, _ -> mapping(Elsewhere)
      }
    },
  )
  |> process.select_record(
    tag: atom.create("tcp_closed"),
    fields: 1,
    mapping: fn(message) {
      case ours(message) {
        True -> mapping(Hangup)
        False -> mapping(Elsewhere)
      }
    },
  )
  |> process.select_record(
    tag: atom.create("tcp_error"),
    fields: 2,
    mapping: fn(message) {
      case ours(message) {
        True -> mapping(Hangup)
        False -> mapping(Elsewhere)
      }
    },
  )
}

/// Writes `data` to `socket`. The error names why the socket could not take
/// it, such as a peer that closed it.
pub fn send(socket: Socket, data: BytesTree) -> Result(Nil, String) {
  case albedo_protect.rescue(fn() { gen_tcp_send(socket, data) }) {
    Error(crash) -> Error(albedo_protect.describe(crash.reason))
    Ok(answer) ->
      case answer == atom.to_dynamic(atom.create("ok")) {
        True -> Ok(Nil)
        False -> Error(refusal(answer))
      }
  }
}

/// The `Reason` of the `{error, Reason}` `gen_tcp` answers with.
fn refusal(answer: Dynamic) -> String {
  decode.run(answer, decode.at([1], decode.dynamic))
  |> result.map(albedo_protect.describe)
  |> result.unwrap(albedo_protect.describe(answer))
}

/// Closes `socket`, ending the peer's end too.
pub fn close(socket: Socket) -> Nil {
  let _ = albedo_protect.rescue(fn() { gen_tcp_close(socket) })
  Nil
}

@external(erlang, "gen_tcp", "connect")
fn connect_to(
  address: #(Atom, String),
  port: Int,
  settings: List(Dynamic),
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "connect")
fn connect_within(
  address: #(Atom, String),
  port: Int,
  settings: List(Dynamic),
  timeout: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, data: BytesTree) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn pair(value: #(Atom, Dynamic)) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn identity(value: a) -> Dynamic

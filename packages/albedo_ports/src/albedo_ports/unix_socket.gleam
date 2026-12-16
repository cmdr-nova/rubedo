//// One connected unix stream socket read as newline-delimited lines, by the
//// process that opened it. The socket hands over one message each time its
//// owner asks with `ready`, so a peer that writes faster than its owner
//// reads waits in the kernel's buffer instead of filling the owner's
//// mailbox. The selector takes only this socket's messages, so a caller's
//// other mail stays where it is.
////
//// Callers own the socket, its path, and what each line means.

import albedo_bytes/term as bytes_term
import albedo_protect
import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Selector}
import gleam/result

/// A connected socket, which the process that opened it reads.
pub type Socket

/// What one connected socket reports.
pub type Event {
  /// A line's bytes without its newline. `complete` is False for the part of
  /// a line that ended at `line_bytes`, as `albedo_ports.LineData` is.
  Line(bytes: BitArray, complete: Bool)
  /// The peer closed the connection, or it failed.
  Closed
  /// A message of another socket.
  Other
}

/// Why a socket did not connect.
pub type ConnectError {
  /// Nothing accepted the connection within the wait.
  TimedOut
  /// Any other reason, named as `gen_tcp` names it (`enoent`,
  /// `econnrefused`, ...).
  Failed(reason: String)
}

/// Connects to the socket at `path`, waiting at most `timeout_ms`. A line
/// longer than `line_bytes` arrives in parts. Nothing arrives before the
/// first `ready`.
pub fn connect(
  path: String,
  line_bytes: Int,
  timeout_ms: Int,
) -> Result(Socket, ConnectError) {
  let settings = [
    atom.to_dynamic(atom.create("local")),
    atom.to_dynamic(atom.create("binary")),
    setting(atom.create("packet"), atom.to_dynamic(atom.create("line"))),
    setting(atom.create("buffer"), dynamic.int(line_bytes)),
    setting(atom.create("active"), dynamic.bool(False)),
  ]
  let address = #(atom.create("local"), path)
  case
    albedo_protect.rescue(fn() {
      gen_tcp_connect(address, 0, settings, timeout_ms)
    })
  {
    Ok(Ok(socket)) -> Ok(socket)
    Ok(Error(reason)) ->
      case reason == atom.to_dynamic(atom.create("timeout")) {
        True -> Error(TimedOut)
        False -> Error(Failed(albedo_protect.describe(reason)))
      }
    Error(crash) -> Error(Failed(albedo_protect.describe(crash.reason)))
  }
}

/// Asks `socket` for its next event. Asking again before it arrives changes
/// nothing, and a closed socket is left alone.
pub fn ready(socket: Socket) -> Nil {
  let once = [
    setting(atom.create("active"), atom.to_dynamic(atom.create("once"))),
  ]
  let _ignored_setopts =
    albedo_protect.rescue(fn() { inet_setopts(socket, once) })
  Nil
}

/// Adds `socket`'s events to `selector`, mapped by `mapping`.
pub fn select(
  selector: Selector(a),
  socket: Socket,
  mapping: fn(Event) -> a,
) -> Selector(a) {
  let from = fn(message: Dynamic, event: fn() -> Event) {
    case
      decode.run(message, decode.at([1], decode.dynamic))
      == Ok(bytes_term.to_dynamic(socket))
    {
      True -> mapping(event())
      False -> mapping(Other)
    }
  }
  selector
  |> process.select_record(atom.create("tcp"), 2, fn(message) {
    use <- from(message)
    decode.run(message, decode.at([2], decode.bit_array))
    |> result.map(line)
    |> result.unwrap(Other)
  })
  |> process.select_record(
    atom.create("tcp_closed"),
    1,
    from(_, fn() { Closed }),
  )
  |> process.select_record(
    atom.create("tcp_error"),
    2,
    from(_, fn() { Closed }),
  )
}

/// A `{packet, line}` message carries its newline, and has none when the line
/// went on past the buffer.
fn line(bytes: BitArray) -> Event {
  let body = bit_array.byte_size(bytes) - 1
  case bit_array.slice(bytes, body, 1), bit_array.slice(bytes, 0, body) {
    Ok(<<"\n">>), Ok(text) -> Line(text, True)
    _, _ -> Line(bytes, False)
  }
}

/// Writes `data` to `socket`. The error names why the socket could not take
/// it, such as a peer that closed it.
pub fn send(socket: Socket, data: BytesTree) -> Result(Nil, String) {
  case albedo_protect.rescue(fn() { gen_tcp_send(socket, data) }) {
    Error(crash) -> Error(albedo_protect.describe(crash.reason))
    Ok(answer) ->
      case answer == atom.to_dynamic(atom.create("ok")) {
        True -> Ok(Nil)
        False ->
          decode.run(answer, decode.at([1], decode.dynamic))
          |> result.unwrap(answer)
          |> albedo_protect.describe
          |> Error
      }
  }
}

/// Closes `socket`, which the peer reads as the end of the connection.
/// Closing a closed socket does nothing.
pub fn close(socket: Socket) -> Nil {
  let _ignored_close = albedo_protect.rescue(fn() { gen_tcp_close(socket) })
  Nil
}

fn setting(name: Atom, value: Dynamic) -> Dynamic {
  bytes_term.to_dynamic(#(name, value))
}

@external(erlang, "gen_tcp", "connect")
fn gen_tcp_connect(
  address: #(Atom, String),
  port: Int,
  settings: List(Dynamic),
  timeout_ms: Int,
) -> Result(Socket, Dynamic)

@external(erlang, "inet", "setopts")
fn inet_setopts(socket: Socket, settings: List(Dynamic)) -> Dynamic

@external(erlang, "gen_tcp", "send")
fn gen_tcp_send(socket: Socket, data: BytesTree) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn gen_tcp_close(socket: Socket) -> Dynamic

//// Local programs run through Erlang ports, read by the process that opened
//// them. Each receive selects only the port's own messages, so a caller's
//// other mail stays in its mailbox.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/result

/// `open_port` settings, spelled as the Erlang terms they encode.
pub type Setting {
  /// `{args, Args}`.
  Args(List(String))
  /// `exit_status`.
  ExitStatus
  /// `binary`.
  Binary
  /// `stderr_to_stdout`.
  StderrToStdout
  /// `hide`.
  Hide
  /// `use_stdio`.
  UseStdio
  /// `{packet, Bytes}`: each message carries a big-endian length header.
  Packet(Int)
  /// `{env, Env}`: a `false` value unsets the variable.
  Env(List(#(Charlist, Dynamic)))
}

/// What a port reported.
pub type Event {
  /// `{data, Bytes}` from a port opened with `Binary`.
  Data(BitArray)
  /// `{exit_status, Status}`.
  Exited(Int)
  /// Any other port message.
  Other
}

type Name {
  SpawnExecutable(String)
}

/// Open `executable` with `settings`. Raises like `erlang:open_port/2`.
pub fn open(executable: String, settings: List(Setting)) -> Port {
  open_port(SpawnExecutable(executable), settings)
}

/// The next message from `port`, or `Error(Nil)` when none arrives within
/// `timeout_ms`.
pub fn next(port: Port, timeout_ms: Int) -> Result(Event, Nil) {
  process.new_selector()
  |> process.select_record(tag: port, fields: 1, mapping: event)
  |> process.selector_receive(timeout_ms)
}

/// Wait for the program behind `port` to exit and answer its status. Other
/// messages from the port are dropped.
pub fn exit_status(port: Port) -> Int {
  let selector =
    process.new_selector()
    |> process.select_record(tag: port, fields: 1, mapping: event)
  case process.selector_receive_forever(selector) {
    Exited(status) -> status
    _ -> exit_status(port)
  }
}

/// Write `data` to `port`, ignoring one that is already closed.
pub fn command(port: Port, data: BitArray) -> Nil {
  let _ = protect.attempt(fn() { port_command(port, data) })
  Nil
}

/// Close `port`, ignoring one that is already closed.
pub fn close(port: Port) -> Nil {
  let _ = protect.attempt(fn() { port_close(port) })
  Nil
}

/// Everything `port` writes until it exits, with its status. Each wait for a
/// message is bounded by `timeout_ms`. A silent port is closed and answers
/// `Error` with the output read so far.
pub fn collect(port: Port, timeout_ms: Int) -> Result(#(Int, BitArray), Nil) {
  collect_loop(port, timeout_ms, <<>>)
}

fn collect_loop(
  port: Port,
  timeout_ms: Int,
  output: BitArray,
) -> Result(#(Int, BitArray), Nil) {
  case next(port, timeout_ms) {
    Ok(Data(bytes)) ->
      collect_loop(port, timeout_ms, <<output:bits, bytes:bits>>)
    Ok(Exited(status)) -> Ok(#(status, output))
    Ok(Other) -> collect_loop(port, timeout_ms, output)
    Error(Nil) -> {
      close(port)
      Error(Nil)
    }
  }
}

/// The path of `name` on `PATH`, as `os:find_executable/1` finds it.
pub fn find_executable(name: String) -> Result(String, Nil) {
  let found = find(charlist.from_string(name))
  // `os:find_executable` answers `false` when nothing matches, so convert
  // only after the result decodes as a charlist.
  case decode.run(found, decode.list(decode.int)) {
    Ok(_) -> Ok(charlist.to_string(unsafe_charlist(found)))
    Error(_) -> Error(Nil)
  }
}

/// The OS process id of a port's program.
pub fn os_pid(port: Port) -> Result(Int, Nil) {
  let info = port_info(port, atom.create("os_pid"))
  decode.run(info, decode.at([1], decode.int)) |> result.replace_error(Nil)
}

fn event(message: Dynamic) -> Event {
  let data = {
    use tag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case atom.to_string(tag) {
      "data" -> decode.success(Data(bytes))
      _ -> decode.failure(Other, "data")
    }
  }
  let exited = {
    use tag <- decode.field(0, atom.decoder())
    use status <- decode.field(1, decode.int)
    case atom.to_string(tag) {
      "exit_status" -> decode.success(Exited(status))
      _ -> decode.failure(Other, "exit_status")
    }
  }
  decode.run(message, decode.at([1], decode.one_of(data, [exited])))
  |> result.unwrap(Other)
}

@external(erlang, "erlang", "open_port")
fn open_port(name: Name, settings: List(Setting)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command(port: Port, data: BitArray) -> Bool

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

@external(erlang, "erlang", "port_info")
fn port_info(port: Port, item: atom.Atom) -> Dynamic

@external(erlang, "os", "find_executable")
fn find(name: Charlist) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_charlist(value: Dynamic) -> Charlist

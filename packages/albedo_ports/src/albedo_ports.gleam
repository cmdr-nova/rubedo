//// Local programs run through Erlang ports, read by the process that opened
//// them. Each receive selects only the port's own messages, so a caller's
//// other mail stays in its mailbox: a port's messages are `{Port, Event}`,
//// and a selector keyed on the port itself matches no other sender.
////
//// Callers own the program, its arguments and environment, and what each
//// outcome means.

import albedo_clock
import albedo_protect
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Selector}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// `open_port` settings, spelled as the Erlang terms they encode.
pub type Setting {
  /// `{args, Args}`.
  Args(List(String))
  /// `{cd, Directory}`.
  Cd(String)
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
  /// `{line, Bytes}`: output arrives as lines of at most `Bytes`.
  Line(Int)
  /// `{env, Env}`: a `false` value unsets the variable.
  Env(List(#(Charlist, Dynamic)))
}

/// What a port reported.
pub type Event {
  /// `{data, Bytes}` from a port opened with `Binary`.
  Data(BitArray)
  /// `{data, {eol | noeol, Bytes}}` from a port opened with `Line`: `bytes`
  /// without its newline, and whether the newline ended it.
  LineData(bytes: BitArray, complete: Bool)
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

/// Open `executable` with `settings`, or the reason `open_port` raised, as
/// `~p` prints it.
pub fn start(
  executable: String,
  settings: List(Setting),
) -> Result(Port, String) {
  albedo_protect.rescue(fn() { open(executable, settings) })
  |> result.map_error(fn(crash) { albedo_protect.describe(crash.reason) })
}

/// The next message from `port`, or `Error(Nil)` when none arrives within
/// `timeout_ms`.
pub fn next(port: Port, timeout_ms: Int) -> Result(Event, Nil) {
  process.new_selector()
  |> select(port, fn(event) { event })
  |> process.selector_receive(timeout_ms)
}

/// Add `port`'s messages to `selector`, mapped by `mapping`.
pub fn select(
  selector: Selector(a),
  port: Port,
  mapping: fn(Event) -> a,
) -> Selector(a) {
  process.select_record(selector, tag: port, fields: 1, mapping: fn(message) {
    mapping(event(message))
  })
}

/// Wait for the program behind `port` to exit and answer its status. Other
/// messages from the port are dropped.
pub fn exit_status(port: Port) -> Int {
  let selector = select(process.new_selector(), port, fn(event) { event })
  case process.selector_receive_forever(selector) {
    Exited(status) -> status
    _ -> exit_status(port)
  }
}

/// Write `data` to `port`, ignoring one that is already closed.
pub fn command(port: Port, data: BitArray) -> Nil {
  let _ignored_send = send(port, bytes_tree.from_bit_array(data))
  Nil
}

/// Write `data` to `port`. A closed port is an error naming why.
pub fn send(port: Port, data: BytesTree) -> Result(Nil, String) {
  albedo_protect.rescue(fn() { port_command(port, data) })
  |> result.replace(Nil)
  |> result.map_error(fn(crash) { albedo_protect.describe(crash.reason) })
}

/// Close `port`, ignoring one that is already closed.
pub fn close(port: Port) -> Nil {
  let _ignored_close = albedo_protect.rescue(fn() { port_close(port) })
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
    Ok(_) -> collect_loop(port, timeout_ms, output)
    Error(Nil) -> {
      close(port)
      Error(Nil)
    }
  }
}

/// How a program ended, from the status `Exited` reports: "exited with status
/// N", or for a signal, which the VM reports as 128 + its number, "was
/// stopped by SIGTERM (status 143)". A shell whose last command a signal
/// ended exits with the same status, so either way the signal ended the work.
pub fn describe_exit(status: Int) -> String {
  let signal = case status - 128 {
    1 -> Ok("SIGHUP")
    2 -> Ok("SIGINT")
    3 -> Ok("SIGQUIT")
    6 -> Ok("SIGABRT")
    9 -> Ok("SIGKILL")
    13 -> Ok("SIGPIPE")
    14 -> Ok("SIGALRM")
    15 -> Ok("SIGTERM")
    _ -> Error(Nil)
  }
  case signal {
    Ok(name) ->
      "was stopped by " <> name <> " (status " <> int.to_string(status) <> ")"
    Error(Nil) -> "exited with status " <> int.to_string(status)
  }
}

/// How long until `deadline`, a monotonic time in milliseconds.
pub fn remaining(deadline: Int) -> Int {
  int.max(0, deadline - albedo_clock.monotonic_ms())
}

/// Send `port`'s program KILL and close `port`. Closing alone closes the
/// pipes, and a child blocked on the network would keep running. Resolving
/// and sending the signal before closing keeps the OS PID valid while the
/// port still owns the child. Falls back from `kill` on `PATH` to standard
/// locations and `/bin/sh`'s builtin `kill` so a restricted `PATH` cannot
/// silently leave a child alive.
pub fn kill(port: Port) -> Nil {
  case os_pid(port) {
    Ok(pid) -> {
      let _killed = kill_pid(pid)
      Nil
    }
    Error(Nil) -> Nil
  }
  close(port)
}

/// Send SIGKILL to positive OS process `pid`, trying `kill` on `PATH`,
/// standard `kill` locations, and `/bin/sh`'s builtin `kill`. Waits up to a
/// second for each attempt and returns `Ok(Nil)` once one exits with status 0.
pub fn kill_pid(pid: Int) -> Result(Nil, Nil) {
  use <- bool.guard(when: pid <= 0, return: Error(Nil))
  let pid_text = int.to_string(pid)
  let path_candidate = case find_executable("kill") {
    Ok(program) -> [#(program, ["-9", pid_text])]
    Error(Nil) -> []
  }
  let candidates =
    list.append(path_candidate, [
      #("/bin/kill", ["-9", pid_text]),
      #("/usr/bin/kill", ["-9", pid_text]),
      #("/bin/sh", ["-c", "kill -9 \"$1\"", "sh", pid_text]),
    ])
    |> list.unique
  try_kill_candidates(candidates)
}

fn try_kill_candidates(
  candidates: List(#(String, List(String))),
) -> Result(Nil, Nil) {
  case candidates {
    [] -> Error(Nil)
    [#(program, args), ..rest] ->
      case start(program, [Args(args), ExitStatus, Binary, Hide]) {
        Ok(killer) ->
          case await_exit_status(killer, albedo_clock.monotonic_ms() + 1000) {
            Ok(0) -> {
              close(killer)
              Ok(Nil)
            }
            _ -> {
              close(killer)
              try_kill_candidates(rest)
            }
          }
        Error(_) -> try_kill_candidates(rest)
      }
  }
}

fn await_exit_status(port: Port, deadline: Int) -> Result(Int, Nil) {
  case next(port, remaining(deadline)) {
    Ok(Exited(status)) -> Ok(status)
    Ok(_) -> await_exit_status(port, deadline)
    Error(Nil) -> Error(Nil)
  }
}

/// The path of `name` on `PATH`, as `os:find_executable/1` finds it.
pub fn find_executable(name: String) -> Result(String, Nil) {
  let found = find(charlist.from_string(name))
  // `os:find_executable` answers `false` when nothing matches, so convert
  // only after the result decodes as a charlist.
  case decode.run(found, decode.list(decode.int)) {
    Ok(codepoints) ->
      list.try_map(codepoints, string.utf_codepoint)
      |> result.map(string.from_utf_codepoints)
    Error(_) -> Error(Nil)
  }
}

/// The OS process id of a port's program.
pub fn os_pid(port: Port) -> Result(Int, Nil) {
  let info = port_info(port, OsPid)
  decode.run(info, decode.at([1], decode.int)) |> result.replace_error(Nil)
}

fn event(message: Dynamic) -> Event {
  let data = {
    use tag <- decode.field(0, atom.decoder())
    use payload <- decode.field(1, decode.dynamic)
    case atom.to_string(tag) {
      "data" -> decode.success(payload_event(payload))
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

/// `Bytes`, or `{eol | noeol, Bytes}` in line mode.
fn payload_event(payload: Dynamic) -> Event {
  let line = {
    use flag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case atom.to_string(flag) {
      "eol" -> decode.success(LineData(bytes, True))
      "noeol" -> decode.success(LineData(bytes, False))
      _ -> decode.failure(Other, "line")
    }
  }
  decode.run(payload, decode.one_of(decode.map(decode.bit_array, Data), [line]))
  |> result.unwrap(Other)
}

type PortInfoItem {
  OsPid
}

@external(erlang, "erlang", "open_port")
fn open_port(name: Name, settings: List(Setting)) -> Port

@external(erlang, "erlang", "port_command")
fn port_command(port: Port, data: BytesTree) -> Bool

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

@external(erlang, "erlang", "port_info")
fn port_info(port: Port, item: PortInfoItem) -> Dynamic

@external(erlang, "os", "find_executable")
fn find(name: Charlist) -> Dynamic

//// Bounded local subprocess runs, such as credential helpers and commands a
//// caller asks for. A command runs with a timeout and a stdout cap. 127 is
//// left for a caller's "this host will not run commands", so a command that
//// cannot run or times out answers 126, and a caller can route around either
//// the same way.

import albedo_clock
import albedo_ports
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

const default_timeout_ms = 15_000

const timeout_cap_ms = 60_000

const stdout_cap_bytes = 65_536

/// PATH, HOME, locale, timezone and proxies: what a CLI needs to find and
/// speak to its own backend, and nothing that could leak the caller's state.
const allowed_environment = [
  "PATH", "HOME", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "HTTP_PROXY",
  "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy",
  "all_proxy", "no_proxy",
]

/// Run a local command with the environment allowlist, stdout cap and timeout
/// cap. Status 126 includes unavailable commands and timeouts.
pub fn execute(
  program: String,
  args: List(String),
  stdin: Option(String),
  timeout_ms: Option(Int),
) -> #(Int, String) {
  run_bounded(program, args, stdin, timeout_ms, command_environment())
}

/// Run a trusted credential helper with explicit port environment overrides.
/// An empty list retains the inherited environment.
pub fn run_with_environment(
  program: String,
  args: List(String),
  stdin: Option(String),
  timeout_ms: Option(Int),
  environment: List(#(String, String)),
) -> #(Int, String) {
  let environment =
    list.map(environment, fn(entry) {
      #(binary_to_list(entry.0), charlist_to_dynamic(binary_to_list(entry.1)))
    })
  run_bounded(program, args, stdin, timeout_ms, environment)
}

fn run_bounded(
  program: String,
  args: List(String),
  stdin: Option(String),
  timeout_ms: Option(Int),
  environment: List(#(Charlist, Dynamic)),
) -> #(Int, String) {
  let timeout = case timeout_ms {
    Some(ms) if ms > 0 -> int.min(ms, timeout_cap_ms)
    _ -> default_timeout_ms
  }
  case executable(program) {
    Error(Nil) -> #(126, program <> " is not on PATH")
    Ok(path) ->
      case
        run(path, args, stdin, environment, timeout, Some(stdout_cap_bytes))
      {
        Exited(status, output) -> #(status, output)
        TimedOut -> #(126, "the command timed out")
      }
  }
}

/// A path in the command is used as given when it names a file; a bare name
/// is looked up on PATH.
fn executable(command: String) -> Result(String, Nil) {
  case string.contains(command, "/") && is_file(command) {
    True -> Ok(command)
    False -> on_path(command)
  }
}

/// The executable `name` on PATH.
pub fn on_path(name: String) -> Result(String, Nil) {
  let found = find_executable(charlist.from_string(name))
  case found == atom.to_dynamic(atom.create("false")) {
    True -> Error(Nil)
    False -> Ok(characters_to_binary(found))
  }
}

/// The port environment for a command: every inherited variable outside the
/// allowlist is removed by name, because a port's environment adds to the
/// inherited one rather than replacing it.
pub fn command_environment() -> List(#(Charlist, Dynamic)) {
  os_env()
  |> list.map(fn(entry) {
    case list.contains(allowed_environment, charlist.to_string(entry.0)) {
      True -> #(entry.0, charlist_to_dynamic(entry.1))
      False -> #(entry.0, dynamic.bool(False))
    }
  })
}

/// A native port environment: names to values, or to `false` to unset.
pub type PortEnvironment =
  List(#(Charlist, Dynamic))

/// The port environment for a child given exactly `given`, keeping only the
/// inherited variables named in `keep`. A port applies its list in order, and a
/// later unset undoes an earlier set, so the removals come first and never
/// name a given variable. Names and values pass through as their bytes.
pub fn exact_environment(
  given: List(#(String, String)),
  keep: List(String),
) -> PortEnvironment {
  let set =
    list.map(given, fn(entry) {
      #(binary_to_list(entry.0), charlist_to_dynamic(binary_to_list(entry.1)))
    })
  let names =
    list.append(
      list.map(set, fn(entry) { entry.0 }),
      list.map(keep, binary_to_list),
    )
  let removed =
    os_env()
    |> list.filter(fn(entry) { !list.contains(names, entry.0) })
    |> list.map(fn(entry) { #(entry.0, dynamic.bool(False)) })
  list.append(removed, set)
}

/// How a port run ended.
pub type Exit {
  /// The child exited with `status` after writing `output`, cut at the cap.
  Exited(status: Int, output: String)
  /// The child was killed at the deadline.
  TimedOut
}

/// Runs `executable` until it exits or `timeout_ms` passes, writing `stdin`
/// first without a newline. `environment` is a native port environment.
/// `cap` bounds the stdout kept; the rest is read and discarded. Stderr is
/// not collected. Nothing the input or the output carries is logged: both
/// can hold credentials.
pub fn run(
  executable: String,
  args: List(String),
  stdin: Option(String),
  environment: List(#(Charlist, Dynamic)),
  timeout_ms: Int,
  cap: Option(Int),
) -> Exit {
  let port =
    albedo_ports.open(executable, [
      albedo_ports.Args(args),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
      albedo_ports.Hide,
      albedo_ports.Env(environment),
    ])
  case stdin {
    Some(data) -> albedo_ports.command(port, bit_array.from_string(data))
    None -> Nil
  }
  // The deadline is computed once and counts down across every chunk, so a
  // child that trickles a byte now and then still times out.
  drain(port, [], 0, cap, albedo_clock.monotonic_ms() + timeout_ms)
}

fn drain(
  port: Port,
  kept: List(BitArray),
  size: Int,
  cap: Option(Int),
  deadline: Int,
) -> Exit {
  // A child that writes without pause always has a message waiting, so the
  // receive alone would never time out: the deadline is checked first.
  let next = case albedo_ports.remaining(deadline) {
    0 -> Error(Nil)
    left -> albedo_ports.next(port, left)
  }
  case next {
    Ok(albedo_ports.Data(data)) -> {
      let #(data, size) = capped(size, cap, data)
      let kept = case data {
        <<>> -> kept
        _ -> [data, ..kept]
      }
      drain(port, kept, size, cap, deadline)
    }
    Ok(albedo_ports.Exited(status)) -> {
      albedo_ports.close(port)
      Exited(status, unchecked_text(bit_array.concat(list.reverse(kept))))
    }
    Ok(_) -> drain(port, kept, size, cap, deadline)
    Error(Nil) -> {
      albedo_ports.kill(port)
      TimedOut
    }
  }
}

/// The part of `data` that fits under `cap` after `size` bytes, and the new
/// size.
fn capped(size: Int, cap: Option(Int), data: BitArray) -> #(BitArray, Int) {
  let length = bit_array.byte_size(data)
  case cap {
    None -> #(data, size + length)
    Some(limit) if size >= limit -> #(<<>>, size)
    Some(limit) if length <= limit - size -> #(data, size + length)
    Some(limit) -> {
      let assert Ok(head) = bit_array.slice(data, 0, limit - size)
      #(head, limit)
    }
  }
}

/// The child's stdout as the caller's text. It is not checked: callers have
/// always read the bytes the child wrote.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "os", "env")
fn os_env() -> List(#(Charlist, Charlist))

@external(erlang, "os", "find_executable")
fn find_executable(name: Charlist) -> Dynamic

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Charlist

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn charlist_to_dynamic(value: Charlist) -> Dynamic

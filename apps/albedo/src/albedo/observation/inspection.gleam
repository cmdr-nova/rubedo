//// Opt-in memory inspection. With `ALBEDO_INSPECT` set to anything but `""`
//// or `"0"`, the daemon joins Erlang distribution as `albedo_<ospid>`, with a
//// cookie kept in `$ALBEDO_HOME/inspect.cookie`, so an operator can attach
//// and call the reports in `albedo_inspect`. The daemon prints its node name
//// at startup (`inspect: node ...`), and test/manual/inspect_daemon.py finds
//// it.
////
//// `ALBEDO_INSPECT_EVERY=N` also appends a report to
//// `$ALBEDO_HOME/inspect.log` every N seconds.

import albedo/lifecycle/lifecycle
import albedo_bytes/digest
import albedo_clock
import albedo_env
import albedo_file
import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/option.{None, Some}
import gleam/string

const epmd_wait_ms = 10_000

/// Join distribution and start the periodic report when inspection is on.
pub fn start(home: String) -> Nil {
  case albedo_env.lookup("ALBEDO_INSPECT") {
    None | Some("") | Some("0") -> Nil
    Some(_) -> {
      let cookie = cookie(albedo_file.join(home, "inspect.cookie"))
      let name = atom.create("albedo_" <> int.to_string(lifecycle.os_pid()))
      case epmd() {
        Error(reason) ->
          io.println("inspect: distribution unavailable: " <> reason)
        Ok(Nil) -> {
          let options =
            dict.from_list([
              #(atom.create("name_domain"), atom.create("shortnames")),
            ])
          case net_kernel_start(name, options) {
            Ok(_) -> {
              let _ = set_cookie(cookie)
              io.println("inspect: node " <> atom.to_string(node()))
            }
            Error(reason) ->
              io.println(
                "inspect: distribution unavailable: " <> string.inspect(reason),
              )
          }
        }
      }
      case albedo_env.lookup("ALBEDO_INSPECT_EVERY") {
        Some(every) ->
          case int.parse(every) {
            Ok(seconds) if seconds > 0 -> {
              let log = albedo_file.join(home, "inspect.log")
              process.spawn_unlinked(fn() { periodic(log, seconds * 1000) })
              Nil
            }
            _ -> Nil
          }
        None -> Nil
      }
    }
  }
}

/// `epmd -daemon` returns once it has forked, and the forked epmd closes the
/// pipe `os:cmd` waits on before it listens. Registering in that gap is
/// refused. Return once epmd answers on the address `net_kernel` registers
/// with.
fn epmd() -> Result(Nil, String) {
  case epmd_answers() {
    True -> Ok(Nil)
    False ->
      case charlist.to_string(os_cmd(charlist.from_string("epmd -daemon"))) {
        "" -> await_epmd(albedo_clock.monotonic_ms() + epmd_wait_ms)
        output -> Error("{epmd," <> json.to_string(json.string(output)) <> "}")
      }
  }
}

fn await_epmd(deadline: Int) -> Result(Nil, String) {
  case epmd_answers() {
    True -> Ok(Nil)
    False ->
      case albedo_clock.monotonic_ms() < deadline {
        True -> {
          process.sleep(10)
          await_epmd(deadline)
        }
        False -> Error("epmd_not_listening")
      }
  }
}

fn epmd_answers() -> Bool {
  case decode.run(epmd_names(#(127, 0, 0, 1)), decode.at([0], atom.decoder())) {
    Ok(tag) -> atom.to_string(tag) == "ok"
    Error(_) -> False
  }
}

/// The saved cookie, or a fresh one saved private to the owner.
fn cookie(path: String) -> Atom {
  case albedo_file.read(path) {
    Ok(<<existing:bytes-size(32), _:bits>>) -> binary_to_atom(existing)
    _ -> {
      let fresh = digest.hex(crypto.strong_random_bytes(16))
      let assert Ok(Nil) = albedo_file.write(path, bit_array.from_string(fresh))
        as "cookie not written"
      let assert Ok(Nil) = albedo_file.change_mode(path, 0o600) as "cookie mode"
      binary_to_atom(bit_array.from_string(fresh))
    }
  }
}

fn periodic(log: String, every: Int) -> Nil {
  process.sleep(every)
  let stamp = rfc3339(albedo_clock.system_seconds())
  let _ =
    albedo_file.append(
      log,
      bit_array.from_string(
        "=== " <> charlist.to_string(stamp) <> "\n" <> report() <> "\n",
      ),
    )
  periodic(log, every)
}

@external(erlang, "albedo_inspect", "report")
fn report() -> String

@external(erlang, "erlang", "binary_to_atom")
fn binary_to_atom(name: BitArray) -> Atom

@external(erlang, "erl_epmd", "names")
fn epmd_names(address: #(Int, Int, Int, Int)) -> Dynamic

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

@external(erlang, "net_kernel", "start")
fn net_kernel_start(
  name: Atom,
  options: dict.Dict(Atom, Atom),
) -> Result(Dynamic, Dynamic)

@external(erlang, "erlang", "set_cookie")
fn set_cookie(cookie: Atom) -> Bool

@external(erlang, "erlang", "node")
fn node() -> Atom

@external(erlang, "calendar", "system_time_to_rfc3339")
fn rfc3339(seconds: Int) -> Charlist

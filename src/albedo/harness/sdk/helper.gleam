//// One-shot Python helpers: runs a script of the kernel's Python tree with
//// the daemon's interpreter and cleaned environment, through the host's
//// `open_kernel_script` (`sdk/host_resources`), sends it one request line
//// on stdin and collects its stdout until it exits. The helper is tied to
//// the calling process: if the caller dies or the wait runs out first, the
//// owner requests cancellation and waits up to five seconds for the Python
//// helper to kill its registered command groups. Cleanup failure is StartFailed.
////
//// A lifetime owner process holds the port. It watches the caller before
//// opening the port, so a caller that dies at any point cancels the helper.
//// Cancellation is one NUL byte on the helper's control stream.

import albedo/harness/sdk/host_resources
import albedo_clock
import albedo_ports
import albedo_protect
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor}
import gleam/int
import gleam/list

/// How a helper run ended.
pub type Outcome {
  /// The helper exited with `status`, having written `output` to stdout.
  Exited(status: Int, output: String)
  /// Startup or cancellation cleanup failed.
  StartFailed(reason: String)
  /// The helper did not exit within the wait.
  TimedOut
}

/// How long cancellation waits for the helper to exit.
const cancel_wait_ms = 5000

/// Runs `script`, a file name in the kernel's Python tree, with `request`
/// and a newline on its stdin, waiting at most `wait` milliseconds. `label`
/// names the OS process (`albedo-<label>`). The helper's stderr is not
/// collected. Without installed host resources it is `StartFailed`.
pub fn run(
  script script: String,
  label label: String,
  request request: String,
  wait wait: Int,
) -> Outcome {
  let caller = process.self()
  let reply = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let watched = process.monitor(caller)
      process.send(reply, run_owned(script, label, request, wait, watched))
    })
  let owned = process.monitor(owner)
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(owned, fn(down) {
      StartFailed(describe(exit_term(down.reason)))
    })
    |> process.selector_receive_forever
  process.demonitor_process(owned)
  answer
}

fn run_owned(
  script: String,
  label: String,
  request: String,
  wait: Int,
  caller: Monitor,
) -> Outcome {
  case
    host_resources.open_kernel_script(
      host_resources.PythonScript(
        script:,
        label:,
        environment: [],
        settings: [],
      ),
    )
  {
    Error(error) -> StartFailed(host_resources.describe(error))
    Ok(port) ->
      case command(port, bit_array.from_string(request <> "\n")) {
        Error(reason) -> cancel(port, StartFailed(reason))
        Ok(Nil) -> collect(port, caller, [], albedo_clock.monotonic_ms() + wait)
      }
  }
}

/// What reaches the owner while it holds the port.
type Event {
  Data(BitArray)
  Status(Int)
  PortExited(reason: Dynamic)
  CallerDown
  Other
}

fn events(port: Port, caller: Result(Monitor, Nil)) -> process.Selector(Event) {
  let selector =
    process.new_selector()
    |> process.select_record(port, 1, fn(message) {
      case decode.run(message, decode.at([1], port_message())) {
        Ok(event) -> event
        Error(_) -> Other
      }
    })
    |> process.select_record(atom.create("EXIT"), 2, fn(message) {
      let port = to_dynamic(port)
      case decode.run(message, decode.at([1], decode.dynamic)) {
        Ok(from) if from == port ->
          case decode.run(message, decode.at([2], decode.dynamic)) {
            Ok(reason) -> PortExited(reason)
            Error(_) -> Other
          }
        _ -> Other
      }
    })
  case caller {
    Ok(caller) ->
      process.select_specific_monitor(selector, caller, fn(_) { CallerDown })
    Error(Nil) -> selector
  }
}

/// `{data, Bytes}` or `{exit_status, Status}` from the port.
fn port_message() -> decode.Decoder(Event) {
  use tag <- decode.field(0, atom.decoder())
  case atom.to_string(tag) {
    "data" ->
      decode.field(1, decode.bit_array, fn(data) { decode.success(Data(data)) })
    "exit_status" ->
      decode.field(1, decode.int, fn(status) { decode.success(Status(status)) })
    _ -> decode.failure(Other, "port message")
  }
}

fn collect(
  port: Port,
  caller: Monitor,
  output: List(BitArray),
  deadline: Int,
) -> Outcome {
  case
    process.selector_receive(
      events(port, Ok(caller)),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
    )
  {
    Ok(Data(data)) -> collect(port, caller, [data, ..output], deadline)
    Ok(Status(status)) ->
      Exited(status, unchecked_text(bit_array.concat(list.reverse(output))))
    Ok(CallerDown) -> cancel(port, TimedOut)
    Ok(PortExited(reason)) -> StartFailed(describe(reason))
    Ok(Other) -> collect(port, caller, output, deadline)
    Error(Nil) -> cancel(port, TimedOut)
  }
}

/// Asks the helper to cancel, then waits for it to exit. Status 125 means its
/// command cleanup failed.
fn cancel(port: Port, outcome: Outcome) -> Outcome {
  let _ = command(port, <<0>>)
  settle(port, outcome, albedo_clock.monotonic_ms() + cancel_wait_ms)
}

fn settle(port: Port, outcome: Outcome, deadline: Int) -> Outcome {
  case
    process.selector_receive(
      events(port, Error(Nil)),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
    )
  {
    Ok(Data(_)) | Ok(Other) -> settle(port, outcome, deadline)
    Ok(Status(125)) -> StartFailed("helper command cleanup failed")
    Ok(Status(_)) -> outcome
    Ok(PortExited(reason)) ->
      case reason == atom.to_dynamic(atom.create("normal")) {
        True -> settle(port, outcome, deadline)
        False -> StartFailed(describe(reason))
      }
    Ok(CallerDown) -> settle(port, outcome, deadline)
    Error(Nil) -> {
      close(port)
      StartFailed("helper cleanup did not acknowledge cancellation")
    }
  }
}

/// The exit reason as the native term it was.
fn exit_term(reason: process.ExitReason) -> Dynamic {
  case reason {
    process.Normal -> atom.to_dynamic(atom.create("normal"))
    process.Killed -> atom.to_dynamic(atom.create("killed"))
    process.Abnormal(reason) -> reason
  }
}

fn describe(reason: Dynamic) -> String {
  albedo_protect.describe(reason)
}

/// Writes `data` to the port. A closed port is an error naming why.
fn command(port: Port, data: BitArray) -> Result(Nil, String) {
  albedo_ports.send(port, bytes_tree.from_bit_array(data))
}

fn close(port: Port) -> Nil {
  albedo_ports.close(port)
}

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

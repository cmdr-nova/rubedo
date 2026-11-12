//// A helper that outlives its wait must not stay behind with the commands it
//// started. The hooks and verifier waits (660 s and 305 s) are too long for
//// an E2E scenario, so this runs the real verifier helper with a short wait.

import albedo/harness/sdk/helper
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub fn cancelled_helper_is_killed_with_its_command_test() -> Nil {
  use directory <- with_directory
  // The command records the helper's pid (its parent) and its own, then
  // outlasts the wait; the helper's own timeout is 300 s.
  let request =
    json.object([
      #("cwd", json.string(directory)),
      #(
        "command",
        json.string(
          "echo $PPID $$ > pids.tmp && mv pids.tmp pids && exec sleep 60",
        ),
      ),
    ])
    |> json.to_string
  cancel_when_ready(request, directory <> "/pids")
  let assert Ok(bytes) = read_file(directory <> "/pids")
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert [helper_pid, command_pid] =
    string.split(string.trim(text), " ")
    |> list.map(int.parse)
    |> result.values
  assert gone(helper_pid, 2000)
  assert gone(command_pid, 2000)
}

@external(erlang, "albedo_helper_test_support", "with_directory")
fn with_directory(body: fn(String) -> Nil) -> Nil

@external(erlang, "albedo_helper_test_support", "gone")
fn gone(os_pid: Int, wait: Int) -> Bool

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

pub fn expired_wait_returns_timeout_test() -> Nil {
  assert helper.run(
      "albedo_verifier.py",
      "verifier",
      "{\"command\":\"sleep 60\"}",
      0,
    )
    == helper.TimedOut
}

@external(erlang, "albedo_helper_test_support", "cancel_when_ready")
fn cancel_when_ready(request: String, ready: String) -> Nil

pub fn successful_helper_exits_without_watchdog_shutdown_failure_test() -> Nil {
  assert helper.run(
      "albedo_verifier.py",
      "verifier",
      "{\"command\":\"exit 0\"}",
      5000,
    )
    == helper.Exited(0, "")
}

pub fn descendants_are_stopped_after_the_command_leader_exits_test() -> Nil {
  use directory <- with_directory
  let request =
    json.object([
      #("cwd", json.string(directory)),
      #("command", json.string("sleep 60 & echo $! > descendant; exit 0")),
    ])
    |> json.to_string
  assert helper.run("albedo_verifier.py", "verifier", request, 5000)
    == helper.Exited(0, "")
  let assert Ok(bytes) = read_file(directory <> "/descendant")
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(pid) = int.parse(string.trim(text))
  assert gone(pid, 2000)
}

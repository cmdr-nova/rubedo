//// A test daemon stops when the process that owns it exits
//// (ALBEDO_PARENT_PID), so a killed runner leaves nothing behind, and its
//// log says why. The gate's reaper (test/reap-daemons.sh) catches a watch
//// that never fires; this checks the watch itself, with a real parent.

import albedo/lifecycle/lifecycle
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/string

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

pub fn a_parent_that_exits_stops_the_daemon_and_says_why_test() -> Nil {
  // A parent that lives until the test kills it.
  let pid =
    os_cmd(charlist.from_string("sleep 60 >/dev/null 2>&1 & echo $!"))
    |> charlist.to_string
    |> string.trim
  let assert Ok(parent) = int.parse(pid)
  let stops = process.new_subject()
  lifecycle.watch_parent_with(pid, process.send(stops, _))
  // Nothing yet: the parent runs.
  assert process.receive(stops, 1500) == Error(Nil)
  let _ = os_cmd(charlist.from_string("kill " <> pid))
  let assert Ok(line) = process.receive(stops, 5000)
  assert line
    == "stopping: parent process "
    <> int.to_string(parent)
    <> " (ALBEDO_PARENT_PID) exited"
  // One stop only.
  assert process.receive(stops, 1500) == Error(Nil)
}

pub fn no_parent_watches_nothing_test() -> Nil {
  let stops = process.new_subject()
  lifecycle.watch_parent_with("", process.send(stops, _))
  lifecycle.watch_parent_with("0", process.send(stops, _))
  assert process.receive(stops, 100) == Error(Nil)
}

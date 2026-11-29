//// A subprocess run keeps only what its cap allows, is killed at its
//// deadline, and does not pass a variable outside the allowlist to the
//// command.

import albedo_clock
import albedo_ports/subprocess
import gleam/erlang/charlist.{type Charlist}
import gleam/option.{None, Some}

pub fn output_past_the_cap_is_dropped_test() -> Nil {
  let assert subprocess.Exited(0, "abc") =
    subprocess.run("/bin/sh", ["-c", "printf abcdef"], None, [], 5000, Some(3))
  let assert subprocess.Exited(3, "in") =
    subprocess.run(
      "/bin/sh",
      ["-c", "head -c 2; exit 3"],
      Some("in"),
      [],
      5000,
      None,
    )
  Nil
}

pub fn a_command_keeps_its_output_whatever_its_status_test() -> Nil {
  let assert #(0, "success") =
    subprocess.execute("sh", ["-c", "printf success"], None, Some(1000))
  let assert #(7, "failure") =
    subprocess.execute("sh", ["-c", "printf failure; exit 7"], None, Some(1000))
  Nil
}

pub fn a_command_past_its_deadline_is_killed_test() -> Nil {
  let assert subprocess.TimedOut =
    subprocess.run("/bin/sh", ["-c", "sleep 30"], None, [], 50, None)
  let assert #(126, "the command timed out") =
    subprocess.execute("sh", ["-c", "sleep 30"], None, Some(50))
  Nil
}

/// A command that never stops writing always has output waiting, and is
/// still killed at its deadline rather than read for as long as it writes.
pub fn a_command_writing_past_its_deadline_is_killed_test() -> Nil {
  let began = albedo_clock.monotonic_ms()
  let assert subprocess.TimedOut =
    subprocess.run("/bin/sh", ["-c", "exec yes"], None, [], 100, Some(16))
  // Far under eunit's five-second limit, which an unbounded read can reach.
  assert albedo_clock.monotonic_ms() - began < 3000
}

pub fn a_variable_outside_the_allowlist_is_removed_test() -> Nil {
  let name = "ALBEDO_PORTS_TEST_SECRET"
  let _ = putenv(charlist.from_string(name), charlist.from_string("hidden"))
  let assert #(0, "") =
    subprocess.execute(
      "sh",
      ["-c", "printf %s \"$" <> name <> "\""],
      None,
      None,
    )
  let assert #(126, _) =
    subprocess.execute("albedo-ports-no-such-program", [], None, None)
  let _ = unsetenv(charlist.from_string(name))
  Nil
}

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool

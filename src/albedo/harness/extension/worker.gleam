//// Startup for the warmer and memory former raw workers.
//// Returned errors and close confirm termination. Abrupt death of the calling
//// preparation process is outside this contract.

import gleam/erlang/process.{type Pid, type Subject}

type Startup(message) {
  Ready(Subject(message))
  Stopped
}

/// `start` sends its inbox once, before entering its existing receive loop.
/// The worker is unlinked and does not retain its preparation caller as owner.
pub fn start(
  start: fn(Subject(Subject(message))) -> Nil,
  wait_ms: Int,
) -> Result(#(Subject(message), fn() -> Nil), Nil) {
  let ready = process.new_subject()
  let pid = process.spawn_unlinked(fn() { start(ready) })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(ready, Ready)
    |> process.select_specific_monitor(monitor, fn(_) { Stopped })
    |> process.selector_receive(wait_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ready(inbox)) -> Ok(#(inbox, fn() { close(pid) }))
    _ -> {
      close(pid)
      // Ready precedes this worker's DOWN, so no reply can arrive after
      // this drain. The subject belongs only to this startup attempt.
      let _ = process.receive(ready, 0)
      Error(Nil)
    }
  }
}

fn close(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

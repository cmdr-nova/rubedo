//// Work run on a helper process that its caller gives up on after a
//// deadline. Use it for work that is not an actor call and whose time a slow
//// disk, a hung mount or a held lock can stretch; for an actor call, use
//// `albedo_process/actor_call`.

import gleam/erlang/process

/// `Ok(run())` when `run` finishes within `ms`, else `Error(Nil)`. A helper
/// that times out is killed, which frees any lock it holds; a system call it
/// is blocked in still returns on its own. A `run` that crashes is `Error(Nil)`.
pub fn run(ms: Int, run: fn() -> a) -> Result(a, Nil) {
  let answer = process.new_subject()
  let helper = process.spawn_unlinked(fn() { process.send(answer, run()) })
  let monitor = process.monitor(helper)
  let received =
    process.new_selector()
    |> process.select_map(answer, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(ms)
  process.demonitor_process(monitor)
  case received {
    Ok(outcome) -> outcome
    Error(Nil) -> {
      process.kill(helper)
      Error(Nil)
    }
  }
}

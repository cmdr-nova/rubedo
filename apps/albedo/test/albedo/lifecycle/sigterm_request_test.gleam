//// SIGTERM's handler is installed once, beside the first registry process,
//// and the supervisor may restart the registry under the same name before
//// the signal comes. The request must reach whichever process holds the
//// name then. The handler's own once-only drain and backstop are checked in
//// a disposable VM (test/harness/daemon/sigterm_test.py).

import albedo/lifecycle/server
import albedo/session/registry
import gleam/erlang/process

pub fn sigterm_reaches_the_registry_restarted_under_its_name_test() -> Nil {
  let name = process.new_name("sigterm_request_test")
  let ready = process.new_subject()
  let seen = process.new_subject()
  let holder = fn() {
    let assert Ok(_) = process.register(process.self(), name)
    process.send(ready, Nil)
    case process.receive_forever(process.named_subject(name)) {
      registry.Shutdown(stop_kernels: False, ..) ->
        process.send(seen, process.self())
      _ -> Nil
    }
  }
  // Installed beside the first registry, as the daemon does.
  let first = process.spawn_unlinked(holder)
  let assert Ok(Nil) = process.receive(ready, 10_000)
  let request = server.sigterm_request(name)
  // The name frees only once `first` has exited, which kill does not wait for.
  let gone = process.monitor(first)
  process.kill(first)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(gone, fn(down) { down })
    |> process.selector_receive(2000)
  let second = process.spawn_unlinked(holder)
  let assert Ok(Nil) = process.receive(ready, 10_000)
  request()
  let assert Ok(drained) = process.receive(seen, 10_000)
  assert drained == second
}

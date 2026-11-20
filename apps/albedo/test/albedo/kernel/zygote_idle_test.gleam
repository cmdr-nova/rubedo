//// The zygote's holder ends it once no fork has been asked for in its idle
//// period, and keeps it while forks keep coming.
////
//// A zygote is a whole interpreter with the spare's imports loaded: one
//// that never ends holds that memory after the wakes stop, and one ended
//// while spares are still forked costs each of them a cold start. E2E
//// waited out a scaled idle minute on a real zygote; here the holder runs
//// over a port to `cat`, which stands in for the zygote and exits when its
//// port closes, with an idle period of half a second. That the real
//// zygote exits when its stdin closes is spare_protocol_test's.

import albedo/kernel/native
import albedo/kernel/spare
import albedo_clock
import albedo_ports/subprocess
import gleam/erlang/process.{type Pid}
import gleam/option.{Some}

const idle_ms = 500

fn holder(owner: Pid, idle_ms: Int) -> Pid {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let assert Ok(cat) = subprocess.on_path("cat")
      let assert Ok(port) = native.open(cat, [native.Binary])
      process.send(ready, Nil)
      spare.serve_zygote(owner, port, "/zygote/s", idle_ms)
    })
  let assert Ok(Nil) = process.receive(ready, 5000)
  pid
}

/// When `pid` ended, in monotonic milliseconds, if within ten seconds.
fn ended_at(pid: Pid) -> Result(Int, Nil) {
  let monitor = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) {
    albedo_clock.monotonic_ms()
  })
  |> process.selector_receive(10_000)
}

pub fn forks_keep_the_zygote_and_an_idle_period_without_one_ends_it_test() -> Nil {
  let zygote = holder(process.self(), idle_ms)
  // Forks asked for more often than the idle period, for longer than it.
  let asking = fn(_ask) {
    process.sleep(idle_ms / 5)
    spare.zygote_path_of(zygote) == Some("/zygote/s")
  }
  assert asking(0) && asking(1) && asking(2) && asking(3) && asking(4)
  assert asking(5) && asking(6) && asking(7) && asking(8) && asking(9)
  let last = albedo_clock.monotonic_ms()
  assert process.is_alive(zygote)
  let assert Ok(ended) = ended_at(zygote)
  // Never before a whole idle period since the last fork.
  assert ended - last >= idle_ms
}

pub fn the_zygote_ends_with_the_runtime_that_started_it_test() -> Nil {
  let owner = process.spawn_unlinked(fn() { process.sleep(60_000) })
  // Idle for a minute: only its owner's end can end it now.
  let zygote = holder(owner, 60_000)
  let killed = albedo_clock.monotonic_ms()
  process.kill(owner)
  let assert Ok(ended) = ended_at(zygote)
  assert ended - killed < 5000
}

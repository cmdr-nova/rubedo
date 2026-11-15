//// Owners for the MCP lifecycle tests: a runtime process that runs jobs
//// the test hands it, so adoption comes from the real runtime, and waits for
//// a process's end.

import gleam/erlang/process.{type Pid, type Subject}

pub type Runtime {
  Runtime(pid: Pid, jobs: Subject(fn() -> Nil))
}

pub fn start_runtime() -> Runtime {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let jobs = process.new_subject()
      process.send(ready, jobs)
      serve(jobs)
    })
  let assert Ok(jobs) = process.receive(ready, 5000)
  Runtime(pid, jobs)
}

fn serve(jobs: Subject(fn() -> Nil)) -> Nil {
  let job = process.receive_forever(jobs)
  job()
  serve(jobs)
}

/// Runs `job` in the runtime process and answers its value.
pub fn on_runtime(runtime: Runtime, job: fn() -> value) -> value {
  let reply = process.new_subject()
  process.send(runtime.jobs, fn() { process.send(reply, job()) })
  let assert Ok(value) = process.receive(reply, 15_000)
  value
}

/// Waits up to ten seconds for the monitored process to end, answering its
/// exit reason.
pub fn down(monitor: process.Monitor) -> process.ExitReason {
  let assert Ok(reason) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      case down {
        process.ProcessDown(reason:, ..) -> reason
        process.PortDown(reason:, ..) -> reason
      }
    })
    |> process.selector_receive(10_000)
  reason
}

/// Kills `pid` and waits for it to end. A process already gone returns.
pub fn kill_wait(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ = down(monitor)
  Nil
}

//// A bounded pool of leases that one manager actor grants its workers,
//// longest wait first. The manager keeps a `Leases` in its state and passes
//// its claim and release messages here; a worker runs a step with `hold`.

import albedo_clock
import albedo_process/actor_call
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/set.{type Set}

pub opaque type Leases {
  Leases(
    limit: Int,
    /// Workers holding a lease.
    busy: Set(Pid),
    /// Workers waiting for one, oldest first.
    waiting: List(#(Pid, Subject(Nil))),
  )
}

/// A pool that lets `limit` workers hold a lease at once.
pub fn new(limit: Int) -> Leases {
  Leases(limit, set.new(), [])
}

/// Read the granted and waiting lease counts without advancing the pool.
pub fn counts(leases: Leases) -> #(Int, Int) {
  #(set.size(leases.busy), list.length(leases.waiting))
}

/// Queues `worker`, whose `reply` hears when its lease is granted.
pub fn claim(leases: Leases, worker: Pid, reply: Subject(Nil)) -> Leases {
  grant(
    Leases(..leases, waiting: list.append(leases.waiting, [#(worker, reply)])),
  )
}

/// Frees `worker`'s lease, or withdraws the claim it stopped waiting for.
pub fn release(leases: Leases, worker: Pid) -> Leases {
  grant(
    Leases(
      ..leases,
      busy: set.delete(leases.busy, worker),
      waiting: list.filter(leases.waiting, fn(entry) { entry.0 != worker }),
    ),
  )
}

/// Frees the leases of workers that died holding one.
pub fn sweep(leases: Leases) -> Leases {
  grant(Leases(..leases, busy: set.filter(leases.busy, process.is_alive)))
}

fn grant(leases: Leases) -> Leases {
  case leases.waiting, set.size(leases.busy) < leases.limit {
    [#(worker, reply), ..rest], True ->
      case process.is_alive(worker) {
        True -> {
          process.send(reply, Nil)
          grant(
            Leases(
              ..leases,
              busy: set.insert(leases.busy, worker),
              waiting: rest,
            ),
          )
        }
        False -> grant(Leases(..leases, waiting: rest))
      }
    _, _ -> leases
  }
}

/// Runs `step` in the calling worker while it holds a lease from `manager`.
/// Error when none came within `timeout_ms`, so the step did not run.
pub fn hold(
  manager: Subject(message),
  claim: fn(Pid, Subject(Nil)) -> message,
  release: fn(Pid) -> message,
  timeout_ms: Int,
  step: fn() -> a,
) -> Result(a, Nil) {
  let worker = process.self()
  let granted =
    actor_call.try_call(manager, albedo_clock.delay_ms(timeout_ms), claim(
      worker,
      _,
    ))
  let outcome = case granted {
    Ok(Nil) -> Ok(step())
    Error(_) -> Error(Nil)
  }
  // After a timeout this withdraws the claim: both share this sender's
  // mailbox order.
  process.send(manager, release(worker))
  outcome
}

//// Provider-neutral admission and resource lifetime for non-replayable image
//// calls. The extension's startup starts one admission for the daemon's
//// store, and each prepared composition holds a lease on its session. A call
//// outlives the composition that admitted it while another lease holds its
//// session, so an extension reload that keeps image generation keeps running
//// calls. Releasing a session's last lease stops its calls. A begun call parks
//// a coordinator; execution claims that coordinator once, and it runs the work
//// in a linked worker that it kills before replying.

import albedo_process/actor_call
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/list
import gleam/string

/// Admission for the daemon's image calls. The extension's startup creates
/// it, and the routes and leases close over it; nothing finds it by name.
pub opaque type Admission(a) {
  Admission(gate: Subject(Gate(a)))
}

/// One admitted call's coordinator. Only `claim` hands it out, once, and
/// `run` requires it.
pub opaque type Call(a) {
  Call(
    gate: Subject(Gate(a)),
    key: Key,
    pid: Pid,
    runs: Subject(Run(a)),
    cancels: Subject(String),
  )
}

/// A started admission and the stop its owner registers. `stop` confirms the
/// admission process is gone; its coordinators then stop their work.
pub type Started(a) {
  Started(admission: Admission(a), stop: fn() -> Nil)
}

/// One prepared composition's hold on its session's calls, with the lifecycle
/// callbacks its owned contribution attaches. `close` releases the hold. When
/// no other lease holds the session, it stops the session's calls and waits
/// for their coordinators to end.
pub type Lease {
  Lease(adopt: fn() -> Result(Nil, String), close: fn() -> Nil)
}

type Key =
  #(String, String)

type Status {
  Parked
  Active
  Cancelling
}

type Entry(a) {
  Entry(call: Call(a), monitor: Monitor, status: Status)
}

type Holder {
  Holder(session: String, monitor: Monitor)
}

type State(a) {
  State(entries: Dict(Key, Entry(a)), leases: Dict(Pid, Holder))
}

type Gate(a) {
  Begin(key: Key, reply: Subject(Bool))
  Lookup(key: Key, reply: Subject(Result(Call(a), Nil)))
  Cancel(key: Key, reply: Subject(Result(Call(a), Nil)))
  /// The cancelling caller saw this coordinator end. Remove only that
  /// incarnation.
  Reap(key: Key, pid: Pid, reply: Subject(Nil))
  Acquire(session: String, lease: Pid, reply: Subject(Nil))
  /// Answers the coordinators the release stopped.
  Release(lease: Pid, reply: Subject(List(Pid)))
  Ended(monitor: Monitor)
  OwnerEnded
}

type Run(a) {
  Run(
    caller: Pid,
    reply: Subject(Result(a, String)),
    work: fn() -> Result(a, String),
  )
}

type Parked(a) {
  Claimed(Run(a))
  Stop
}

type Outcome(a) {
  Replied(Result(a, String))
  Stopped(String)
  WorkerEnded
}

const timeout_ms = 600_000

const caller_grace_ms = 15_000

const gate_ms = 5000

const parked_ms = 60_000

const max_calls = 512

const max_session_calls = 8

const cancelled = "cancelled; upstream may have completed"

const owner_ended = "admission owner ended"

/// Start an admission that ends with `owner`, such as the store's owner.
pub fn start(owner: Pid) -> Result(Started(a), Nil) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let owner = process.monitor(owner)
      let inbox = process.new_subject()
      process.send(ready, inbox)
      serve(inbox, owner, process.self(), State(dict.new(), dict.new()))
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(ready, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(gate_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ok(inbox)) -> Ok(Started(Admission(inbox), fn() { stop(pid) }))
    _ -> {
      stop(pid)
      // Readiness precedes this process's DOWN, so this drain is final.
      let _ = process.receive(ready, 0)
      Error(Nil)
    }
  }
}

/// Hold `session`'s calls for one prepared composition. The lease ends with
/// the preparation's owners like any owned resource, and the runtime adopts
/// and closes it with the composition.
pub fn lease(
  admission: Admission(a),
  owner: extension.PreparationOwner,
  session: String,
) -> Result(Lease, Nil) {
  case worker.start(owner, hold, gate_ms) {
    Error(Nil) -> Error(Nil)
    Ok(worker.Started(inbox, adopt, close)) -> {
      let acquired = case process.subject_owner(inbox) {
        Ok(pid) ->
          case gate_call(admission.gate, Acquire(session, pid, _)) {
            Ok(Nil) -> Ok(pid)
            Error(_) -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
      case acquired {
        Ok(pid) ->
          Ok(
            Lease(adopt, fn() {
              release(admission.gate, pid)
              close()
            }),
          )
        Error(Nil) -> {
          close()
          Error(Nil)
        }
      }
    }
  }
}

/// A lease does no work. It ends when its owners do, or when it is closed.
fn hold(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(Nil) -> hold(running)
    Error(Nil) -> Nil
  }
}

/// Release one lease and wait for the coordinators that release stopped.
/// Repeating it, or releasing after the admission ended, stops nothing.
fn release(gate: Subject(Gate(a)), lease: Pid) -> Nil {
  case gate_call(gate, Release(lease, _)) {
    Ok(stopped) -> list.each(stopped, await_end)
    Error(_) -> Nil
  }
}

fn await_end(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let ended =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(gate_ms)
  case ended {
    Ok(Nil) -> Nil
    Error(Nil) -> process.demonitor_process(monitor)
  }
}

fn stop(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

/// Whether `id` is 1 to 128 ASCII letters, digits, hyphens, or underscores.
pub fn valid_id(id: String) -> Bool {
  let size = string.byte_size(id)
  size > 0 && size <= 128 && id_bytes(bit_array.from_string(id))
}

fn id_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bits>> ->
      {
        { byte >= 0x30 && byte <= 0x39 }
        || { byte >= 0x41 && byte <= 0x5A }
        || { byte >= 0x61 && byte <= 0x7A }
        || byte == 0x2D
        || byte == 0x5F
      }
      && id_bytes(rest)
    _ -> False
  }
}

/// Admit a call before any provider request. A duplicate, a full session or
/// admission, a session no lease holds, or an unavailable admission refuses
/// it.
pub fn begin(
  admission: Admission(a),
  session: String,
  call: String,
) -> Result(Nil, String) {
  case valid_id(call) {
    False -> Error("invalid image generation call_id")
    True ->
      case gate_call(admission.gate, Begin(#(session, call), _)) {
        Ok(True) -> Ok(Nil)
        _ -> Error("image generation admission unavailable or full")
      }
  }
}

/// Claim a begun call's coordinator for execution. A missing begin is always
/// refused: cancellation may already have removed it.
pub fn claim(
  admission: Admission(a),
  session: String,
  call: String,
) -> Result(Call(a), String) {
  case gate_call(admission.gate, Lookup(#(session, call), _)) {
    Ok(Ok(call)) -> Ok(call)
    _ ->
      Error(
        "image generation begin missing, cancelled, or expired; do not replay",
      )
  }
}

/// Run `work` once in the claimed call's cancellable worker.
pub fn run(
  call: Call(a),
  work: fn() -> Result(a, String),
) -> Result(a, String) {
  let monitor = process.monitor(call.pid)
  let reply = process.new_subject()
  process.send(call.runs, Run(process.self(), reply, work))
  let answer =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(timeout_ms + caller_grace_ms)
  case answer {
    Ok(Ok(result)) -> {
      process.demonitor_process(monitor)
      result
    }
    Ok(Error(_)) -> uncertain("cancelled or expired")
    Error(Nil) -> {
      process.demonitor_process(monitor)
      let _ = cancel_key(call.gate, call.key, timeout_ms + caller_grace_ms)
      uncertain("deadline exceeded")
    }
  }
}

/// Cancel a begun or running call and wait for its coordinator and worker to
/// stop before releasing its slot. An unknown call is already gone.
pub fn cancel(
  admission: Admission(a),
  session: String,
  call: String,
) -> Result(Nil, String) {
  cancel_within(admission, session, call, timeout_ms + caller_grace_ms)
}

@internal
pub fn cancel_within(
  admission: Admission(a),
  session: String,
  call: String,
  wait_ms: Int,
) -> Result(Nil, String) {
  cancel_key(admission.gate, #(session, call), wait_ms)
}

fn cancel_key(
  gate: Subject(Gate(a)),
  key: Key,
  wait_ms: Int,
) -> Result(Nil, String) {
  case gate_call(gate, Cancel(key, _)) {
    Ok(Ok(call)) -> {
      let monitor = process.monitor(call.pid)
      let stopped =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(wait_ms)
      case stopped {
        Ok(Nil) -> {
          let _ = gate_call(gate, Reap(key, call.pid, _))
          Ok(Nil)
        }
        Error(Nil) -> {
          process.demonitor_process(monitor)
          Error("image cancellation timed out")
        }
      }
    }
    Ok(Error(Nil)) -> Ok(Nil)
    Error(_) -> Error("image cancellation unavailable")
  }
}

fn gate_call(
  gate: Subject(Gate(a)),
  message: fn(Subject(reply)) -> Gate(a),
) -> Result(reply, actor_call.CallError) {
  actor_call.try_call(gate, gate_ms, message)
}

/// One bounded live-slot owner. No tombstones or cancellation barriers.
fn serve(
  inbox: Subject(Gate(a)),
  owner: Monitor,
  gate: Pid,
  state: State(a),
) -> Nil {
  let message =
    process.new_selector()
    |> process.select(inbox)
    |> process.select_monitors(fn(down) {
      case down.monitor == owner {
        True -> OwnerEnded
        False -> Ended(down.monitor)
      }
    })
    |> process.selector_receive_forever
  case message {
    OwnerEnded -> Nil
    _ -> serve(inbox, owner, gate, step(inbox, gate, state, message))
  }
}

fn step(
  inbox: Subject(Gate(a)),
  gate: Pid,
  state: State(a),
  message: Gate(a),
) -> State(a) {
  let State(entries, leases) = state
  case message {
    Begin(key, reply) -> {
      let session_calls =
        dict.fold(entries, 0, fn(count, other: Key, _) {
          case other.0 == key.0 {
            True -> count + 1
            False -> count
          }
        })
      case
        !held(leases, key.0)
        || dict.has_key(entries, key)
        || dict.size(entries) >= max_calls
        || session_calls >= max_session_calls
      {
        True -> {
          process.send(reply, False)
          state
        }
        False ->
          case park(inbox, gate, key) {
            Ok(entry) -> {
              process.send(reply, True)
              State(..state, entries: dict.insert(entries, key, entry))
            }
            Error(Nil) -> {
              process.send(reply, False)
              state
            }
          }
      }
    }
    Lookup(key, reply) ->
      case dict.get(entries, key) {
        Ok(Entry(call, _, Parked) as entry) -> {
          process.send(reply, Ok(call))
          State(
            ..state,
            entries: dict.insert(entries, key, Entry(..entry, status: Active)),
          )
        }
        _ -> {
          process.send(reply, Error(Nil))
          state
        }
      }
    Cancel(key, reply) ->
      case dict.get(entries, key) {
        Ok(entry) -> {
          process.send(entry.call.cancels, cancelled)
          process.send(reply, Ok(entry.call))
          State(
            ..state,
            entries: dict.insert(
              entries,
              key,
              Entry(..entry, status: Cancelling),
            ),
          )
        }
        Error(Nil) -> {
          process.send(reply, Error(Nil))
          state
        }
      }
    Reap(key, pid, reply) -> {
      let next = case dict.get(entries, key) {
        Ok(entry) if entry.call.pid == pid ->
          case process.is_alive(pid) {
            False -> {
              process.demonitor_process(entry.monitor)
              State(..state, entries: dict.delete(entries, key))
            }
            True -> state
          }
        _ -> state
      }
      process.send(reply, Nil)
      next
    }
    Acquire(session, lease, reply) -> {
      let monitor = process.monitor(lease)
      process.send(reply, Nil)
      State(
        ..state,
        leases: dict.insert(leases, lease, Holder(session, monitor)),
      )
    }
    Release(lease, reply) ->
      case dict.get(leases, lease) {
        Ok(holder) -> {
          process.demonitor_process(holder.monitor)
          let #(next, stopped) =
            drain(
              State(..state, leases: dict.delete(leases, lease)),
              holder.session,
            )
          process.send(reply, stopped)
          next
        }
        Error(Nil) -> {
          process.send(reply, [])
          state
        }
      }
    Ended(monitor) -> {
      let ended =
        dict.filter(leases, fn(_, holder) { holder.monitor == monitor })
      case dict.to_list(ended) {
        [#(lease, holder), ..] ->
          drain(
            State(..state, leases: dict.delete(leases, lease)),
            holder.session,
          ).0
        [] ->
          State(
            ..state,
            entries: dict.filter(entries, fn(_, entry) {
              entry.monitor != monitor
            }),
          )
      }
    }
    OwnerEnded -> state
  }
}

fn held(leases: Dict(Pid, Holder), session: String) -> Bool {
  dict.fold(leases, False, fn(found, _, holder) {
    found || holder.session == session
  })
}

/// Once no lease holds `session`, stop its calls as if the admission had
/// ended, and answer every coordinator still holding one of its slots.
fn drain(state: State(a), session: String) -> #(State(a), List(Pid)) {
  case held(state.leases, session) {
    True -> #(state, [])
    False -> {
      let entries =
        dict.map_values(state.entries, fn(key, entry) {
          case key.0 == session, entry.status {
            False, _ | True, Cancelling -> entry
            True, _ -> {
              process.send(entry.call.cancels, owner_ended)
              Entry(..entry, status: Cancelling)
            }
          }
        })
      let stopped =
        dict.fold(entries, [], fn(pids, key, entry) {
          case key.0 == session {
            True -> [entry.call.pid, ..pids]
            False -> pids
          }
        })
      #(State(..state, entries:), stopped)
    }
  }
}

/// Start a parked coordinator and wait for its subjects.
fn park(inbox: Subject(Gate(a)), gate: Pid, key: Key) -> Result(Entry(a), Nil) {
  let ready = process.new_subject()
  let pid = process.spawn_unlinked(fn() { coordinate(gate, ready) })
  let monitor = process.monitor(pid)
  let subjects =
    process.new_selector()
    |> process.select_map(ready, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive_forever
  case subjects {
    Ok(#(runs, cancels)) ->
      Ok(Entry(Call(inbox, key, pid, runs, cancels), monitor, Parked))
    Error(Nil) -> Error(Nil)
  }
}

/// Parked coordinators cannot consume quota. Their slot expires in one minute.
fn coordinate(
  gate: Pid,
  ready: Subject(#(Subject(Run(a)), Subject(String))),
) -> Nil {
  let gate_monitor = process.monitor(gate)
  let runs = process.new_subject()
  let cancels = process.new_subject()
  process.send(ready, #(runs, cancels))
  let parked =
    process.new_selector()
    |> process.select_map(runs, Claimed)
    |> process.select_map(cancels, fn(_) { Stop })
    |> process.select_specific_monitor(gate_monitor, fn(_) { Stop })
    |> process.selector_receive(parked_ms)
  case parked {
    Ok(Claimed(run)) -> execute(run, gate_monitor, cancels)
    _ -> Nil
  }
  process.demonitor_process(gate_monitor)
}

fn execute(
  run: Run(a),
  gate_monitor: Monitor,
  cancels: Subject(String),
) -> Nil {
  let caller_monitor = process.monitor(run.caller)
  process.trap_exits(True)
  let results = process.new_subject()
  let work = run.work
  let worker =
    process.spawn(fn() {
      let reply = case albedo_protect.attempt(work) {
        Ok(reply) -> reply
        Error(_) -> uncertain("request worker failed")
      }
      process.send(results, reply)
    })
  let worker_monitor = process.monitor(worker)
  let outcome =
    process.new_selector()
    |> process.select_map(results, Replied)
    |> process.select_map(cancels, Stopped)
    |> process.select_specific_monitor(gate_monitor, fn(_) {
      Stopped(owner_ended)
    })
    |> process.select_specific_monitor(caller_monitor, fn(_) {
      Stopped("request caller ended")
    })
    |> process.select_specific_monitor(worker_monitor, fn(_) { WorkerEnded })
    |> process.selector_receive(timeout_ms)
  let reply = case outcome {
    Ok(Replied(reply)) -> reply
    Ok(Stopped(why)) -> {
      process.kill(worker)
      await_down(worker_monitor)
      uncertain(why)
    }
    Ok(WorkerEnded) -> uncertain("request worker ended")
    Error(Nil) -> uncertain("deadline exceeded")
  }
  // Even a result can precede worker termination. Keep the slot until its
  // socket owner is gone.
  let stop_monitor = process.monitor(worker)
  process.unlink(worker)
  process.kill(worker)
  await_down(stop_monitor)
  process.demonitor_process(worker_monitor)
  process.demonitor_process(caller_monitor)
  process.send(run.reply, reply)
}

fn await_down(monitor: Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}

fn uncertain(why: String) -> Result(a, String) {
  Error(
    "image generation "
    <> why
    <> "; outcome unknown; do not automatically retry",
  )
}

//// Provider-neutral admission and resource lifetime for non-replayable image
//// calls. The extension's startup supervises one gate and an unnamed coordinator
//// factory supervisor under `OneForAll`, and each prepared composition holds a
//// lease on its session that monitors the gate and re-acquires if the gate
//// restarts. A lease also monitors the tree's owner, and stops looking for a
//// gate once the owner exits because supervision gave up or the store closed. A call outlives the composition that admitted it while another
//// lease holds its session, so an extension reload that keeps image generation
//// keeps running calls. Releasing a session's last lease stops its calls. A
//// begun call parks a coordinator; execution claims that coordinator once, and
//// it runs the work in a linked worker that it kills before replying.

import albedo_process
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/network_context
import albedo_sdk/release_operations
import albedo_sdk/supervisor_owner
import albedo_sdk/worker
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string

/// Admission for the daemon's image calls. The extension's startup creates
/// it with a fresh per-admission name so callers reach the supervised gate
/// across restarts without any global name discovery.
pub opaque type Admission(a) {
  /// `owner` owns the supervision tree and outlives its restarts. It exits
  /// once supervision gives up or the store closes, and the gate never
  /// returns after that.
  Admission(gate_name: process.Name(Gate(a)), owner: Pid)
}

/// One admitted call's coordinator. Only `claim` hands it out, once, and
/// `run` requires it.
pub opaque type Call(a) {
  Call(
    gate_name: process.Name(Gate(a)),
    key: Key,
    pid: Pid,
    runs: Subject(Run(a)),
    cancels: Subject(String),
    gate_pid: Pid,
  )
}

/// A started admission and the stop its owner registers. `stop` confirms the
/// admission supervision tree is gone; its coordinators then stop their work.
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

type CoordData(a) =
  #(Subject(Run(a)), Subject(String))

type CoordFactory(a) =
  factory_supervisor.Supervisor(#(Key, Pid), CoordData(a))

type State(a) {
  State(
    gate_name: process.Name(Gate(a)),
    factory: Option(CoordFactory(a)),
    deferred_begins: List(#(Key, Subject(Bool))),
    entries: Dict(Key, Entry(a)),
    leases: Dict(Pid, Holder),
  )
}

type Gate(a) {
  AttachFactory(factory: CoordFactory(a))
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
  ParkedStop
  ParkedTimeout
}

type LeaseState {
  LeaseState(gate_pid: Pid, gate_monitor: Monitor)
}

type LeaseEvent {
  LifetimeEvent(worker.Signal)
  GateEnded(process.Down)
  OwnerEnded(process.Down)
}

type Outcome(a) {
  Replied(Result(a, String))
  Stopped(String)
  WorkerEnded
}

const timeout_ms = 600_000

const caller_grace_ms = 15_000

const gate_ms = 5000

const lease_retry_ms = 5

const parked_ms = 60_000

const max_calls = 512

const max_session_calls = 8

const cancelled = "cancelled; upstream may have completed"

const owner_ended = "admission owner ended"

/// The live PID of `admission`'s gate actor, or `Error(Nil)` if stopped or
/// currently restarting under its supervisor.
pub fn gate_pid(admission: Admission(a)) -> Result(Pid, Nil) {
  process.named(admission.gate_name)
}

/// Start a supervised admission owned by `owner`, registering shutdown with
/// `register` (typically `storage.stop_before_close`).
pub fn start_supervised(
  owner: Pid,
  register: fn(fn() -> Nil) -> Result(Nil, String),
) -> Result(Admission(a), String) {
  let gate_name = process.new_name("albedo_imagegen_admission")
  use admission_owner <- result.map(supervisor_owner.start_owned(
    owner,
    fn() { start_tree(gate_name) },
    register,
  ))
  Admission(gate_name, admission_owner)
}

/// Start an admission that ends with `owner`, such as the store's owner.
pub fn start(owner: Pid) -> Result(Started(a), Nil) {
  let stops = process.new_subject()
  let register = fn(stop) {
    process.send(stops, stop)
    Ok(Nil)
  }
  let outcome = case owner == process.self() {
    False -> start_supervised(owner, register)
    True -> {
      let started = process.new_subject()
      let _pid =
        network_context.spawn_unlinked(fn() {
          process.send(started, start_supervised(owner, register))
        })
      case process.receive(started, gate_ms) {
        Ok(outcome) -> outcome
        Error(Nil) -> Error("admission startup timed out")
      }
    }
  }
  case outcome, process.receive(stops, 0) {
    Ok(admission), Ok(stop) -> Ok(Started(admission, stop))
    Ok(_), Error(Nil) | Error(_), _ -> {
      case process.receive(stops, 0) {
        Ok(stop) -> stop()
        Error(Nil) -> Nil
      }
      Error(Nil)
    }
  }
}

fn start_tree(gate_name: process.Name(Gate(a))) -> Result(Pid, String) {
  static_supervisor.new(static_supervisor.OneForAll)
  |> static_supervisor.restart_tolerance(intensity: 10, period: 60)
  |> static_supervisor.add(supervision.worker(fn() { start_gate(gate_name) }))
  |> static_supervisor.add(
    supervision.supervisor(fn() { start_factory(gate_name) }),
  )
  |> static_supervisor.start
  |> result.map(fn(started) { started.pid })
  |> result.map_error(string.inspect)
}

fn start_gate(
  gate_name: process.Name(Gate(a)),
) -> actor.StartResult(Subject(Gate(a))) {
  actor.new_with_initialiser(gate_ms, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(fn(down) { Ended(down.monitor) })
    let state =
      State(
        gate_name:,
        factory: None,
        deferred_begins: [],
        entries: dict.new(),
        leases: dict.new(),
      )
    Ok(
      actor.initialised(state)
      |> actor.selecting(selector)
      |> actor.returning(self),
    )
  })
  |> actor.named(gate_name)
  |> actor.on_message(fn(state, message) {
    actor.continue(step(state, message))
  })
  |> actor.start
}

fn start_factory(
  gate_name: process.Name(Gate(a)),
) -> actor.StartResult(CoordFactory(a)) {
  let builder =
    factory_supervisor.worker_child(start_coordinator)
    |> factory_supervisor.restart_strategy(supervision.Temporary)
    |> factory_supervisor.timeout(0)
  use started <- result.map(factory_supervisor.start(builder))
  process.send(process.named_subject(gate_name), AttachFactory(started.data))
  started
}

/// Hold `session`'s calls for one prepared composition. The lease ends with
/// the preparation's owners like any owned resource, and the runtime adopts
/// and closes it with the composition.
pub fn lease(
  admission: Admission(a),
  owner: extension.PreparationOwner,
  session: String,
) -> Result(Lease, Nil) {
  let gate_name = admission.gate_name
  let admission_owner = admission.owner
  case
    worker.spawn_owned(
      owner,
      gate_ms,
      fn() { acquire_initial_lease(gate_name, session) },
      fn(state, lifetime) {
        let ended = process.monitor(admission_owner)
        run_lease(gate_name, session, state, ended, lifetime)
      },
      fn(state) { process.demonitor_process(state.gate_monitor) },
    )
  {
    Error(Nil) -> Error(Nil)
    Ok(#(handle, _)) -> {
      let pid = worker.pid(handle)
      Ok(
        Lease(fn() { worker.adopt_handle(handle) }, fn() {
          release(gate_name, pid)
          worker.close_all([handle], gate_ms)
        }),
      )
    }
  }
}

fn acquire_initial_lease(
  gate_name: process.Name(Gate(a)),
  session: String,
) -> Result(#(LeaseState, Nil), Nil) {
  case process.named(gate_name) {
    Error(Nil) -> Error(Nil)
    Ok(pid) -> {
      let gate_monitor = process.monitor(pid)
      case gate_call(gate_name, Acquire(session, process.self(), _)) {
        Ok(Nil) -> Ok(#(LeaseState(pid, gate_monitor), Nil))
        Error(_) -> {
          process.demonitor_process(gate_monitor)
          Error(Nil)
        }
      }
    }
  }
}

fn run_lease(
  gate_name: process.Name(Gate(a)),
  session: String,
  state: LeaseState,
  owner: Monitor,
  lifetime: worker.Lifetime,
) -> Nil {
  case process.named(gate_name) == Ok(state.gate_pid) {
    True -> hold_lease(gate_name, session, state, owner, lifetime)
    False -> {
      process.demonitor_process(state.gate_monitor)
      reacquire_lease(gate_name, session, owner, lifetime)
    }
  }
}

fn hold_lease(
  gate_name: process.Name(Gate(a)),
  session: String,
  state: LeaseState,
  owner: Monitor,
  lifetime: worker.Lifetime,
) -> Nil {
  let selector =
    worker.signals(lifetime)
    |> process.map_selector(LifetimeEvent)
    |> process.select_specific_monitor(state.gate_monitor, GateEnded)
    |> process.select_specific_monitor(owner, OwnerEnded)
  case process.selector_receive_forever(selector) {
    LifetimeEvent(worker.Ended) -> process.demonitor_process(state.gate_monitor)
    LifetimeEvent(worker.Adoption(caller, reply)) -> {
      worker.acknowledge(lifetime, caller, reply)
      hold_lease(gate_name, session, state, owner, lifetime)
    }
    GateEnded(_) -> {
      process.demonitor_process(state.gate_monitor)
      reacquire_lease(gate_name, session, owner, lifetime)
    }
    OwnerEnded(_) -> {
      process.demonitor_process(state.gate_monitor)
      idle_lease(lifetime)
    }
  }
}

fn reacquire_lease(
  gate_name: process.Name(Gate(a)),
  session: String,
  owner: Monitor,
  lifetime: worker.Lifetime,
) -> Nil {
  case acquire_initial_lease(gate_name, session) {
    Ok(#(next_state, Nil)) ->
      hold_lease(gate_name, session, next_state, owner, lifetime)
    Error(Nil) -> {
      let selector =
        worker.signals(lifetime)
        |> process.map_selector(LifetimeEvent)
        |> process.select_specific_monitor(owner, OwnerEnded)
      case process.selector_receive(selector, lease_retry_ms) {
        Ok(LifetimeEvent(worker.Ended)) -> Nil
        Ok(LifetimeEvent(worker.Adoption(caller, reply))) -> {
          worker.acknowledge(lifetime, caller, reply)
          reacquire_lease(gate_name, session, owner, lifetime)
        }
        Ok(OwnerEnded(_)) -> idle_lease(lifetime)
        Ok(GateEnded(_)) | Error(Nil) ->
          reacquire_lease(gate_name, session, owner, lifetime)
      }
    }
  }
}

/// The admission's owner exited, so supervision gave up or the store closed,
/// and no gate will return. The lease answers its lifetime until it ends
/// rather than look for one.
fn idle_lease(lifetime: worker.Lifetime) -> Nil {
  case process.selector_receive_forever(worker.signals(lifetime)) {
    worker.Ended -> Nil
    worker.Adoption(caller, reply) -> {
      worker.acknowledge(lifetime, caller, reply)
      idle_lease(lifetime)
    }
  }
}

/// Release one lease and wait for the coordinators that release stopped.
/// Repeating it, or releasing after the admission ended, stops nothing.
fn release(gate_name: process.Name(Gate(a)), lease: Pid) -> Nil {
  case gate_call(gate_name, Release(lease, _)) {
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

/// Whether `id` is 1 to 128 ASCII letters, digits, hyphens, or underscores.
pub fn valid_id(id: String) -> Bool {
  let size = string.code_unit_size(id)
  size > 0 && size <= 128 && id_bytes(bit_array.from_string(id))
}

fn id_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bits>> -> is_id_byte(byte) && id_bytes(rest)
    _ -> False
  }
}

fn is_id_byte(byte: Int) -> Bool {
  is_ascii_alnum(byte) || byte == 0x2D || byte == 0x5F
}

fn is_ascii_alnum(byte: Int) -> Bool {
  { byte >= 0x30 && byte <= 0x39 }
  || { byte >= 0x41 && byte <= 0x5A }
  || { byte >= 0x61 && byte <= 0x7A }
}

/// Admit a call before any provider request. A duplicate, a full session or
/// admission, a session no lease holds, or an unavailable admission refuses
/// it.
pub fn begin(
  admission: Admission(a),
  session: String,
  call: String,
) -> Result(Nil, String) {
  use <- bool.guard(
    when: !valid_id(call),
    return: Error("invalid image generation call_id"),
  )
  case gate_call(admission.gate_name, Begin(#(session, call), _)) {
    Ok(True) -> Ok(Nil)
    _ -> Error("image generation admission unavailable or full")
  }
}

/// Claim a begun call's coordinator for execution. A missing begin is always
/// refused: cancellation may already have removed it.
pub fn claim(
  admission: Admission(a),
  session: String,
  call: String,
) -> Result(Call(a), String) {
  case gate_call(admission.gate_name, Lookup(#(session, call), _)) {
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
    Ok(Error(_)) ->
      case process.is_alive(call.gate_pid) {
        False -> uncertain(owner_ended)
        True -> uncertain("cancelled or expired")
      }
    Error(Nil) -> {
      process.demonitor_process(monitor)
      let _cancelled =
        cancel_key(call.gate_name, call.key, timeout_ms + caller_grace_ms)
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
  cancel_key(admission.gate_name, #(session, call), wait_ms)
}

fn cancel_key(
  gate_name: process.Name(Gate(a)),
  key: Key,
  wait_ms: Int,
) -> Result(Nil, String) {
  case gate_call(gate_name, Cancel(key, _)) {
    Ok(Ok(call)) -> {
      let monitor = process.monitor(call.pid)
      let stopped =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive(wait_ms)
      case stopped {
        Ok(Nil) -> {
          let _reaped = gate_call(gate_name, Reap(key, call.pid, _))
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
  gate_name: process.Name(Gate(a)),
  message: fn(Subject(reply)) -> Gate(a),
) -> Result(reply, actor_call.CallError) {
  actor_call.try_call(process.named_subject(gate_name), gate_ms, message)
}

/// One bounded live-slot owner. No tombstones or cancellation barriers.
fn step(state: State(a), message: Gate(a)) -> State(a) {
  let State(_gate_name, factory, deferred_begins, _, leases) = state
  case message {
    AttachFactory(attached) -> {
      let ready_state =
        State(..state, factory: Some(attached), deferred_begins: [])
      list.fold(list.reverse(deferred_begins), ready_state, fn(acc, pending) {
        let #(key, reply) = pending
        do_begin(acc, attached, key, reply)
      })
    }
    Begin(key, reply) ->
      case factory {
        None ->
          State(..state, deferred_begins: [#(key, reply), ..deferred_begins])
        Some(attached) -> do_begin(state, attached, key, reply)
      }
    Lookup(key, reply) -> lookup_parked(state, key, reply)
    Cancel(key, reply) -> cancel_entry(state, key, reply)
    Reap(key, pid, reply) -> {
      let next = reap_entry(state, key, pid)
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
    Release(lease, reply) -> release_holder(state, lease, reply)
    Ended(monitor) -> monitor_ended(state, monitor)
  }
}

fn lookup_parked(
  state: State(a),
  key: Key,
  reply: Subject(Result(Call(a), Nil)),
) -> State(a) {
  case dict.get(state.entries, key) {
    Ok(Entry(call, _, Parked) as entry) -> {
      process.send(reply, Ok(call))
      State(
        ..state,
        entries: dict.insert(state.entries, key, Entry(..entry, status: Active)),
      )
    }
    _ -> {
      process.send(reply, Error(Nil))
      state
    }
  }
}

fn cancel_entry(
  state: State(a),
  key: Key,
  reply: Subject(Result(Call(a), Nil)),
) -> State(a) {
  case dict.get(state.entries, key) {
    Ok(entry) -> {
      process.send(entry.call.cancels, cancelled)
      process.send(reply, Ok(entry.call))
      State(
        ..state,
        entries: dict.insert(
          state.entries,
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
}

fn release_holder(
  state: State(a),
  lease: Pid,
  reply: Subject(List(Pid)),
) -> State(a) {
  case dict.get(state.leases, lease) {
    Ok(holder) -> {
      process.demonitor_process(holder.monitor)
      let #(next, stopped) =
        drain(
          State(..state, leases: dict.delete(state.leases, lease)),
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
}

fn monitor_ended(state: State(a), monitor: Monitor) -> State(a) {
  let ended =
    dict.filter(state.leases, fn(_, holder) { holder.monitor == monitor })
  case dict.to_list(ended) {
    [#(lease, holder), ..] ->
      drain(
        State(..state, leases: dict.delete(state.leases, lease)),
        holder.session,
      ).0
    [] ->
      State(
        ..state,
        entries: dict.filter(state.entries, fn(_, entry) {
          entry.monitor != monitor
        }),
      )
  }
}

fn reap_entry(state: State(a), key: Key, pid: Pid) -> State(a) {
  case dict.get(state.entries, key) {
    Ok(entry) if entry.call.pid == pid ->
      case process.is_alive(pid) {
        False -> {
          process.demonitor_process(entry.monitor)
          State(..state, entries: dict.delete(state.entries, key))
        }
        True -> state
      }
    _ -> state
  }
}

fn do_begin(
  state: State(a),
  factory: CoordFactory(a),
  key: Key,
  reply: Subject(Bool),
) -> State(a) {
  let State(gate_name, _, _, entries, leases) = state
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
      case park(gate_name, factory, process.self(), key) {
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

fn held(leases: Dict(Pid, Holder), session: String) -> Bool {
  dict.fold(leases, False, fn(found, _, holder) {
    found || holder.session == session
  })
}

/// Once no lease holds `session`, stop its calls as if the admission had
/// ended, and answer every coordinator still holding one of its slots.
fn drain(state: State(a), session: String) -> #(State(a), List(Pid)) {
  use <- bool.guard(when: held(state.leases, session), return: #(state, []))
  let entries =
    dict.map_values(state.entries, fn(key, entry) {
      cancel_session_entry(session, key, entry)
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

fn cancel_session_entry(
  session: String,
  key: Key,
  entry: Entry(a),
) -> Entry(a) {
  case key.0 == session, entry.status {
    False, _ | True, Cancelling -> entry
    True, _ -> {
      process.send(entry.call.cancels, owner_ended)
      Entry(..entry, status: Cancelling)
    }
  }
}

/// Start a parked coordinator under `factory` and wait for its subjects.
fn park(
  gate_name: process.Name(Gate(a)),
  factory: CoordFactory(a),
  gate: Pid,
  key: Key,
) -> Result(Entry(a), Nil) {
  case factory_supervisor.start_child(factory, #(key, gate)) {
    Ok(actor.Started(pid:, data: #(runs, cancels))) -> {
      let monitor = process.monitor(pid)
      Ok(Entry(Call(gate_name, key, pid, runs, cancels, gate), monitor, Parked))
    }
    Error(_) -> Error(Nil)
  }
}

/// Parked coordinators cannot consume quota. Their slot expires in one minute.
fn start_coordinator(arg: #(Key, Pid)) -> actor.StartResult(CoordData(a)) {
  let #(_key, gate) = arg
  actor.new_with_initialiser(gate_ms, fn(self) {
    let gate_monitor = process.monitor(gate)
    let runs = process.new_subject()
    let cancels = process.new_subject()
    let ready_timer = process.new_subject()
    let coord_pid = process.self()
    let _timer_pid =
      network_context.spawn(fn() { parked_timer(coord_pid, ready_timer, self) })
    use cancel_timer <- result.try(
      process.receive(ready_timer, gate_ms)
      |> result.replace_error("coordinator timer failed to start"),
    )
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_map(runs, Claimed)
      |> process.select_map(cancels, fn(_) { ParkedStop })
      |> process.select_specific_monitor(gate_monitor, fn(_) { ParkedStop })
    Ok(
      actor.initialised(#(gate_monitor, cancels, cancel_timer))
      |> actor.selecting(selector)
      |> actor.returning(#(runs, cancels)),
    )
  })
  |> actor.on_message(fn(coord, message) {
    let #(gate_monitor, cancels, cancel_timer) = coord
    process.send(cancel_timer, Nil)
    case message {
      Claimed(run) -> execute(run, gate_monitor, cancels)
      ParkedStop | ParkedTimeout -> Nil
    }
    process.demonitor_process(gate_monitor)
    actor.stop()
  })
  |> actor.start
}

fn parked_timer(
  coord_pid: Pid,
  ready_timer: Subject(Subject(Nil)),
  self: Subject(Parked(a)),
) -> Nil {
  let stop_timer = process.new_subject()
  let coord_down = process.monitor(coord_pid)
  process.send(ready_timer, stop_timer)
  let outcome =
    process.new_selector()
    |> process.select_map(stop_timer, fn(_) { Nil })
    |> process.select_specific_monitor(coord_down, fn(_) { Nil })
    |> process.selector_receive(parked_ms)
  case outcome {
    Ok(Nil) -> Nil
    Error(Nil) -> process.send(self, ParkedTimeout)
  }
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
    network_context.spawn(fn() {
      let reply =
        release_operations.run_result("imagegen", fn() {
          case albedo_protect.attempt(work) {
            Ok(reply) -> reply
            Error(_) -> uncertain("request worker failed")
          }
        })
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
      albedo_process.unlink_and_kill(worker)
      await_down(worker_monitor)
      uncertain(why)
    }
    Ok(WorkerEnded) -> uncertain("request worker ended")
    Error(Nil) -> uncertain("deadline exceeded")
  }
  // Even a result can precede worker termination. Keep the slot until its
  // socket owner is gone.
  let stop_monitor = process.monitor(worker)
  albedo_process.unlink_and_kill(worker)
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

//// Background jobs that run at most once at a time per key.
////
//// Contract:
////
//// - `start(once, key, job)` claims the key before `job` begins. When the key
////   is already claimed it returns `Error(Nil)` and `job` never starts; there
////   is no queue and no second run after the first finishes.
//// - Keys are namespaced by the handle, so equal key strings under different
////   namespaces do not block each other. Name the namespace after the owning
////   module.
//// - The returned process runs the job and holds its claim. Killing it cancels
////   the job. A monitor retires its claim after exit; admission also removes
////   a claim only after its exact worker is dead, so
////   a caller that monitors it can start the key again once it is down. A
////   caller that dies before its job starts releases the claim too.
//// - Claims live for the daemon's lifetime in one table; keys are stored as
////   strings and never become atoms.
////
//// `start` does not wait for the job. A job's result is the job's own effect,
//// such as a cache it writes.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}

/// A namespace of single-flight keys.
pub opaque type Once {
  Once(namespace: String)
}

/// The handle for `namespace`.
pub fn new(namespace: String) -> Once {
  Once(namespace)
}

/// Runs `job` in a new process unless `key` is already running in this
/// namespace. Returns the process holding the claim when it started.
pub fn start(once: Once, key: String, job: fn() -> Nil) -> Result(Pid, Nil) {
  let claim = #(once.namespace, key)
  let caller = process.self()
  let started = process.new_subject()
  let go = reference_tag(reference.new())
  // The claimed process runs the job itself. A separate monitor only retires
  // the claim, so killing the returned process cannot leave an unlinked job
  // behind.
  let worker =
    process.spawn_unlinked(fn() {
      run(
        caller,
        process.unsafely_create_subject(process.self(), go),
        started,
        job,
      )
    })
  let monitor = process.monitor(worker)
  case claim_for(claim, worker) {
    True -> {
      process.spawn_unlinked(fn() { retire(claim, worker) })
      process.send(process.unsafely_create_subject(worker, go), Nil)
      let answer =
        process.new_selector()
        |> process.select_map(started, fn(_) { Ok(worker) })
        |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      answer
    }
    False -> {
      process.kill(worker)
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(_) { Nil })
      |> process.selector_receive_forever
      Error(Nil)
    }
  }
}

/// The worker starts `job` once its claim is held, unless its caller died
/// meanwhile.
fn run(
  caller: Pid,
  go: Subject(Nil),
  started: Subject(Nil),
  job: fn() -> Nil,
) -> Nil {
  let caller_monitor = process.monitor(caller)
  let granted =
    process.new_selector()
    |> process.select_map(go, fn(_) { True })
    |> process.select_specific_monitor(caller_monitor, fn(_) { False })
    |> process.selector_receive_forever
  case granted && process.is_alive(caller) {
    True -> {
      process.demonitor_process(caller_monitor)
      process.send(started, Nil)
      job()
    }
    False -> Nil
  }
}

/// Claims `claim` for `worker`, first releasing a claim whose holder is dead.
fn claim_for(claim: #(String, String), worker: Pid) -> Bool {
  case registry_claim(AlbedoSdkOnce, claim, worker) {
    True -> True
    False -> {
      let found = registry_lookup(AlbedoSdkOnce, claim)
      case found == atom.to_dynamic(atom.create("undefined")) {
        True -> claim_for(claim, worker)
        False -> {
          let previous = element(2, found)
          case process.is_alive(previous) {
            True -> False
            False -> {
              registry_release(AlbedoSdkOnce, claim, previous)
              claim_for(claim, worker)
            }
          }
        }
      }
    }
  }
}

fn retire(claim: #(String, String), worker: Pid) -> Nil {
  let monitor = process.monitor(worker)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
  registry_release(AlbedoSdkOnce, claim, worker)
}

/// The registry table, the atom `albedo_sdk_once`.
type Table {
  AlbedoSdkOnce
}

@external(erlang, "albedo_registry", "claim")
fn registry_claim(table: Table, id: #(String, String), holder: Pid) -> Bool

/// `{ok, Holder}`, or `undefined` when no claim is held.
@external(erlang, "albedo_registry", "lookup")
fn registry_lookup(table: Table, id: #(String, String)) -> Dynamic

@external(erlang, "albedo_registry", "release")
fn registry_release(table: Table, id: #(String, String), holder: Pid) -> Nil

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> a

@external(erlang, "gleam_stdlib", "identity")
fn reference_tag(reference: Reference) -> Dynamic

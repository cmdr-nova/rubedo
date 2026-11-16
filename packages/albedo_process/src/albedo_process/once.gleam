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
//// - Claims live for the VM's lifetime in one table; keys are stored as
////   strings and never become atoms.
////
//// `start` does not wait for the job. A job's result is the job's own effect,
//// such as a cache it writes.
////
//// The claims are rows of the public ETS table `albedo_process_once`, which
//// `ets:insert_new` makes atomic. The first caller that finds no table starts
//// an unlinked owner that creates it and then idles, so the table outlives
//// every caller. A creator that loses the race acknowledges the winner's table
//// and exits. A killed owner takes the table and its claims with it, and the
//// next caller creates both again. That is the one exception to "at most once
//// at a time": a job still running when its owner was killed keeps running,
//// and a later `start` of the same key can run beside it. Nothing stops the
//// owner except killing it by hand.

import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/string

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

/// A claim: the namespace and the key, both strings.
type Claim =
  #(String, String)

/// Claims `claim` for `worker`, first releasing a claim whose holder is dead.
/// A table that vanished between calls reads as holding nothing, and the next
/// round creates it again.
fn claim_for(claim: Claim, worker: Pid) -> Bool {
  ensure_table()
  case
    unless_missing(
      fn() { insert_new(AlbedoProcessOnce, #(claim, worker)) },
      False,
    )
  {
    True -> True
    False ->
      case unless_missing(fn() { lookup(AlbedoProcessOnce, claim) }, []) {
        [#(_, previous), ..] ->
          case process.is_alive(previous) {
            True -> False
            False -> {
              release(claim, previous)
              claim_for(claim, worker)
            }
          }
        [] -> claim_for(claim, worker)
      }
  }
}

fn retire(claim: Claim, worker: Pid) -> Nil {
  let monitor = process.monitor(worker)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
  release(claim, worker)
}

/// Removes `claim` only while `holder` still holds it, so a holder cannot
/// release a claim a later holder has taken since.
fn release(claim: Claim, holder: Pid) -> Nil {
  unless_missing(
    fn() {
      delete_object(AlbedoProcessOnce, #(claim, holder))
      Nil
    },
    Nil,
  )
}

/// Starts the table's owner when there is no table.
fn ensure_table() -> Nil {
  case ets_whereis(AlbedoProcessOnce) == undefined() {
    False -> Nil
    True -> {
      let ready = process.new_subject()
      let owner = process.spawn_unlinked(fn() { own_table(ready) })
      let monitor = process.monitor(owner)
      let started =
        process.new_selector()
        |> process.select_map(ready, fn(_) { Ok(Nil) })
        |> process.select_specific_monitor(monitor, Error)
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      case started {
        Ok(Nil) -> Nil
        Error(down) ->
          panic as { "once table did not start: " <> string.inspect(down) }
      }
    }
  }
}

/// The creator whose `ets:new` wins owns the table and idles for the VM's
/// lifetime. A losing creator acknowledges the existing table and exits.
fn own_table(ready: Subject(Nil)) -> Nil {
  case
    albedo_protect.rescue(fn() {
      ets_new(AlbedoProcessOnce, [Public, NamedTable])
    })
  {
    Ok(_) -> {
      process.send(ready, Nil)
      process.sleep_forever()
    }
    Error(crash) ->
      case ets_whereis(AlbedoProcessOnce) == undefined() {
        True -> albedo_protect.raise(crash)
        False -> process.send(ready, Nil)
      }
  }
}

/// `run()`, or `missing` when it raises `badarg`, which an ETS call does when
/// its table is gone. Any other exception is raised again.
fn unless_missing(run: fn() -> a, missing: a) -> a {
  case albedo_protect.rescue(run) {
    Ok(value) -> value
    Error(crash) ->
      case crash.reason == atom.to_dynamic(atom.create("badarg")) {
        True -> missing
        False -> albedo_protect.raise(crash)
      }
  }
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// The claim table, the atom `albedo_process_once`.
type Table {
  AlbedoProcessOnce
}

/// `ets:new` options, the atoms `public` and `named_table`. The table is a
/// `set`, ETS's default.
type TableOption {
  Public
  NamedTable
}

@external(erlang, "ets", "new")
fn ets_new(name: Table, options: List(TableOption)) -> Table

/// The table's identifier, or `undefined` when it does not exist.
@external(erlang, "ets", "whereis")
fn ets_whereis(name: Table) -> Dynamic

@external(erlang, "ets", "insert_new")
fn insert_new(table: Table, row: #(Claim, Pid)) -> Bool

@external(erlang, "ets", "lookup")
fn lookup(table: Table, claim: Claim) -> List(#(Claim, Pid))

@external(erlang, "ets", "delete_object")
fn delete_object(table: Table, row: #(Claim, Pid)) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn reference_tag(reference: Reference) -> Dynamic

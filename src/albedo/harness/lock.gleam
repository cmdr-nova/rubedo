//// A mutex per key within this node. A waiter is granted the lock the moment
//// its holder releases it or exits. `global:trans` instead retries after
//// random sleeps of up to 125 ms, then 250 ms, and so on, so a settings read
//// that met another read waited tens of milliseconds for a lock held well
//// under one.
////
//// One owner process, registered as `albedo_lock`, holds every key. The
//// first caller that needs it starts it.

import albedo/harness/sdk/protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/string

/// A request to the owner. `tag` names one acquisition.
type Request {
  Acquire(key: Dynamic, waiter: Waiter)
  Release(key: Dynamic, tag: Reference)
  Cancel(key: Dynamic, tag: Reference)
}

/// A held key: its holder's acquisition and monitor, and the waiters in
/// arrival order.
pub type Held {
  Held(holder: Reference, monitor: Monitor, waiting: List(Waiter))
}

/// A process waiting for a key, and where its grant goes.
pub type Waiter {
  Waiter(pid: Pid, tag: Reference, granted: Subject(Nil))
}

/// The registered name, the atom `albedo_lock`.
type Name {
  AlbedoLock
}

/// `{ok, run()}` under `key`, or `busy` when the lock is not granted within
/// `timeout` milliseconds. A `timeout` that is not an integer, such as
/// `infinity`, waits until the lock is granted. The lock is released however
/// `run` ends.
pub fn trans(key: key, run: fn() -> a, timeout: Dynamic) -> Dynamic {
  let key = coerce(key)
  let server = server()
  let server_monitor = process.monitor(server)
  let tag = reference.new()
  let granted = process.new_subject()
  process.send(
    requests(server),
    Acquire(key, Waiter(process.self(), tag, granted)),
  )
  let selector =
    process.new_selector()
    |> process.select_map(granted, fn(_) { True })
    |> process.select_specific_monitor(server_monitor, fn(_) { False })
  let answer = case decode.run(timeout, decode.int) {
    Ok(ms) -> process.selector_receive(selector, ms)
    Error(_) -> Ok(process.selector_receive_forever(selector))
  }
  case answer {
    Ok(True) ->
      run_then(fn() { coerce(#(atom.create("ok"), run())) }, fn() {
        process.send(requests(server), Release(key, tag))
        process.demonitor_process(server_monitor)
      })
    Ok(False) -> busy()
    Error(Nil) -> {
      process.send(requests(server), Cancel(key, tag))
      process.demonitor_process(server_monitor)
      // A grant that crossed the cancel is released by the owner.
      let _ =
        process.new_selector()
        |> process.select(granted)
        |> process.selector_receive(0)
      busy()
    }
  }
}

fn busy() -> Dynamic {
  atom.to_dynamic(atom.create("busy"))
}

/// Requests reach the owner tagged with its registered name.
fn requests(owner: Pid) -> Subject(Request) {
  process.unsafely_create_subject(owner, coerce(AlbedoLock))
}

/// The registered owner, started by whichever caller needs it first.
fn server() -> Pid {
  let found = whereis(AlbedoLock)
  case found == atom.to_dynamic(atom.create("undefined")) {
    False -> coerce(found)
    True -> {
      let ready = process.new_subject()
      let owner = process.spawn_unlinked(fn() { owner(ready) })
      let monitor = process.monitor(owner)
      let started =
        process.new_selector()
        |> process.select_map(ready, fn(_) { Ok(Nil) })
        |> process.select_specific_monitor(monitor, Error)
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      case started {
        Ok(Nil) -> server()
        Error(down) ->
          panic as { "lock owner did not start: " <> string.inspect(down) }
      }
    }
  }
}

/// A losing creator acknowledges the registered owner and exits.
fn owner(ready: Subject(Nil)) -> Nil {
  let won = protect.attempt(fn() { register(AlbedoLock, process.self()) })
  process.send(ready, Nil)
  case won {
    Ok(True) -> loop(dict.new())
    _ -> Nil
  }
}

type Event {
  Asked(Request)
  HolderDown(process.Down)
}

/// The owner's receive loop over every held key. It is public so a test can
/// trace the state it is called with.
pub fn loop(locks: Dict(Dynamic, Held)) -> Nil {
  let event =
    process.new_selector()
    |> process.select_map(requests(process.self()), Asked)
    |> process.select_monitors(HolderDown)
    |> process.selector_receive_forever
  loop(case event {
    Asked(Acquire(key, waiter)) ->
      case dict.get(locks, key) {
        Ok(held) ->
          dict.insert(
            locks,
            key,
            Held(..held, waiting: list.append(held.waiting, [waiter])),
          )
        Error(Nil) -> grant(locks, key, waiter, [])
      }
    Asked(Release(key, tag)) -> release(locks, key, tag)
    Asked(Cancel(key, tag)) -> cancel(locks, key, tag)
    HolderDown(down) -> holder_down(locks, down.monitor)
  })
}

fn grant(
  locks: Dict(Dynamic, Held),
  key: Dynamic,
  waiter: Waiter,
  waiting: List(Waiter),
) -> Dict(Dynamic, Held) {
  process.send(waiter.granted, Nil)
  dict.insert(
    locks,
    key,
    Held(waiter.tag, process.monitor(waiter.pid), waiting),
  )
}

fn release(
  locks: Dict(Dynamic, Held),
  key: Dynamic,
  tag: Reference,
) -> Dict(Dynamic, Held) {
  case dict.get(locks, key) {
    Ok(held) if held.holder == tag -> {
      process.demonitor_process(held.monitor)
      case held.waiting {
        [next, ..rest] -> grant(locks, key, next, rest)
        [] -> dict.delete(locks, key)
      }
    }
    _ -> locks
  }
}

/// A waiter that gave up leaves the queue. One granted meanwhile releases.
fn cancel(
  locks: Dict(Dynamic, Held),
  key: Dynamic,
  tag: Reference,
) -> Dict(Dynamic, Held) {
  case dict.get(locks, key) {
    Ok(held) if held.holder == tag -> release(locks, key, tag)
    Ok(held) ->
      dict.insert(
        locks,
        key,
        Held(
          ..held,
          waiting: list.filter(held.waiting, fn(waiter) { waiter.tag != tag }),
        ),
      )
    Error(Nil) -> locks
  }
}

/// A holder that exits releases its lock.
fn holder_down(
  locks: Dict(Dynamic, Held),
  monitor: Monitor,
) -> Dict(Dynamic, Held) {
  let found =
    dict.to_list(locks)
    |> list.find(fn(entry) { { entry.1 }.monitor == monitor })
  case found {
    Ok(#(key, held)) -> release(locks, key, held.holder)
    Error(Nil) -> locks
  }
}

/// `run()`, then `after()` however `run` ends. Gleam has no try/after.
@external(erlang, "albedo_lock", "run_then")
fn run_then(run: fn() -> a, after: fn() -> Nil) -> a

@external(erlang, "erlang", "whereis")
fn whereis(name: Name) -> Dynamic

@external(erlang, "erlang", "register")
fn register(name: Name, pid: Pid) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

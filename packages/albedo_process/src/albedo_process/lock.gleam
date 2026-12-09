//// A mutex per key within this node. A waiter is granted the lock the moment
//// its holder releases it or exits. `global:trans` instead retries after
//// random sleeps of up to 125 ms, then 250 ms, and so on, so a short read
//// that met another waited tens of milliseconds for a lock held well under
//// one.
////
//// One owner process, registered as `albedo_process_lock`, holds every key.
//// The first caller that needs it starts it. Keys are compared as terms, so
//// give each use a key type its module owns.

import albedo_process
import albedo_process/internal/term
import albedo_protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list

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

/// The registered name, the atom `albedo_process_lock`.
type Name {
  AlbedoProcessLock
}

/// How long `hold` waits for its key.
pub type Wait {
  /// At most this many milliseconds.
  Within(milliseconds: Int)
  /// Until the lock is granted.
  Forever
}

/// `run()` under `key`, or `Error(Nil)` without running it when the lock is
/// not granted within `wait`. The lock is released however `run` ends, and
/// when its holder exits. The wait does not limit a `run` that has started.
/// Nested holds of one key in one process wait for themselves.
pub fn hold(key: key, wait: Wait, run: fn() -> a) -> Result(a, Nil) {
  let key = term.to_dynamic(key)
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
  let answer = case wait {
    Within(milliseconds) -> process.selector_receive(selector, milliseconds)
    Forever -> Ok(process.selector_receive_forever(selector))
  }
  case answer {
    Ok(True) ->
      Ok(
        albedo_protect.finally(run, fn() {
          process.send(requests(server), Release(key, tag))
          process.demonitor_process(server_monitor)
        }),
      )
    // The owner exited before it granted the key.
    Ok(False) -> Error(Nil)
    Error(Nil) -> {
      process.send(requests(server), Cancel(key, tag))
      process.demonitor_process(server_monitor)
      // A grant that crossed the cancel is released by the owner.
      let _ =
        process.new_selector()
        |> process.select(granted)
        |> process.selector_receive(0)
      Error(Nil)
    }
  }
}

/// Requests reach the owner tagged with its registered name.
fn requests(owner: Pid) -> Subject(Request) {
  process.unsafely_create_subject(
    owner,
    atom.to_dynamic(atom.create("albedo_process_lock")),
  )
}

/// The registered owner, started by whichever caller needs it first.
fn server() -> Pid {
  case albedo_process.decode_pid(whereis(AlbedoProcessLock)) {
    Ok(pid) -> pid
    Error(Nil) -> {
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
        Error(down) -> {
          // nolint: avoid_panic -- Infallible lock owner spawn only fails if the VM cannot start it.
          panic as {
            "lock owner did not start: " <> albedo_process.describe_down(down)
          }
        }
      }
    }
  }
}

/// A losing creator acknowledges the registered owner and exits.
fn owner(ready: Subject(Nil)) -> Nil {
  let won =
    albedo_protect.attempt(fn() { register(AlbedoProcessLock, process.self()) })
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

@external(erlang, "erlang", "whereis")
fn whereis(name: Name) -> Dynamic

@external(erlang, "erlang", "register")
fn register(name: Name, pid: Pid) -> Bool

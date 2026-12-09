//// Values kept for the VM's lifetime under a key, each until it expires.
////
//// Contract:
////
//// - `new(namespace, decoder)` uses the decoder on every read. A mismatched
////   value is a miss. Define each stable namespace in its owning module.
//// - `put_until` keeps a value until an absolute system time in
////   milliseconds, for expiry times that come from a server or a clock
////   reading. `put_for` keeps a value for an elapsed duration measured on the
////   monotonic clock, so a change to the wall clock does not shorten or
////   extend it.
//// - `get` returns the value only while the current time is before its
////   deadline. The owner sweeps expired entries every second and before writes.
////   Each namespace holds at most 1024 entries, evicting the oldest write.
//// - Entries outlive the process that stored them and are lost when the
////   VM stops. Nothing is written to disk.
//// - Times are read unscaled from the VM: `albedo_clock.set_scale` does not
////   change when an entry expires.
////
//// A put replaces the previous entry for the key. Concurrent puts to one key
//// leave one of the values; there is no read-modify-write operation.

import albedo_clock
import albedo_process/actor_call
import albedo_process/internal/term
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/result

/// A namespace of expiring values of one type.
pub opaque type Memo(value) {
  Memo(namespace: String, decoder: decode.Decoder(value))
}

type Deadline {
  SystemBefore(ms: Int)
  MonotonicBefore(ms: Int)
}

/// The handle for `namespace`. See the module contract on owning a namespace.
pub fn new(namespace: String, decoder: decode.Decoder(value)) -> Memo(value) {
  Memo(namespace, decoder)
}

/// Keeps `value` under `key` until the system time reaches `system_ms`.
pub fn put_until(
  memo: Memo(value),
  key: String,
  value: value,
  until system_ms: Int,
) -> Nil {
  native_put(memo.namespace, key, #(value, SystemBefore(system_ms)))
}

/// Keeps `value` under `key` for `elapsed_ms` of monotonic time from now.
pub fn put_for(
  memo: Memo(value),
  key: String,
  value: value,
  for elapsed_ms: Int,
) -> Nil {
  native_put(memo.namespace, key, #(
    value,
    MonotonicBefore(albedo_clock.monotonic_ms() + elapsed_ms),
  ))
}

/// The value under `key`, unless it is absent or expired.
pub fn get(memo: Memo(value), key: String) -> Result(value, Nil) {
  case native_get(memo.namespace, key) {
    Ok(#(value, deadline)) ->
      case live(deadline) {
        True -> decode.run(value, memo.decoder) |> result.replace_error(Nil)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// Drops the entry under `key`, expired or not.
pub fn remove(memo: Memo(value), key: String) -> Nil {
  native_remove(memo.namespace, key)
}

fn live(deadline: Deadline) -> Bool {
  case deadline {
    SystemBefore(ms) -> albedo_clock.system_ms() < ms
    MonotonicBefore(ms) -> albedo_clock.monotonic_ms() < ms
  }
}

fn native_put(
  namespace: String,
  key: String,
  entry: #(value, Deadline),
) -> Nil {
  let #(value, deadline) = entry
  let _ignored_put =
    actor_call.try_call(owner(), call_timeout_ms, Put(
      namespace,
      key,
      #(term.to_dynamic(value), deadline),
      _,
    ))
  Nil
}

fn native_get(namespace: String, key: String) -> Result(Entry, Nil) {
  actor_call.try_call(owner(), call_timeout_ms, Get(namespace, key, _))
  |> result.unwrap(Error(Nil))
}

fn native_remove(namespace: String, key: String) -> Nil {
  let _ignored_remove =
    actor_call.try_call(owner(), call_timeout_ms, Remove(namespace, key, _))
  Nil
}

// One owner serializes cache mutation, capacity eviction, and expiry
// sweeping. The first call starts it under the name `albedo_process_memo`.

const capacity = 1024

const sweep_ms = 1000

/// The wait `gen_server:call` used before this owner was a Gleam actor.
const call_timeout_ms = 5000

type Entry =
  #(Dynamic, Deadline)

type Message {
  Put(namespace: String, key: String, entry: Entry, reply: Subject(Nil))
  Get(namespace: String, key: String, reply: Subject(Result(Entry, Nil)))
  Remove(namespace: String, key: String, reply: Subject(Nil))
  Sweep
}

/// Each entry carries the write order that capacity eviction compares.
type State {
  State(namespaces: Dict(String, Dict(String, #(Int, Entry))), writes: Int)
}

fn owner() -> Subject(Message) {
  let name = owner_name()
  case process.named(name) {
    Ok(_) -> Nil
    Error(Nil) -> start_owner(name)
  }
  process.named_subject(name)
}

/// Starts the owner from a short-lived process, so the owner is not linked
/// to whichever caller happened to need it first. A concurrent start that
/// loses the name race exits normally.
fn start_owner(name: process.Name(Message)) -> Nil {
  let done = process.new_subject()
  let starter =
    process.spawn_unlinked(fn() {
      let _started =
        actor.new_with_initialiser(call_timeout_ms, fn(self) {
          process.send_after(self, sweep_ms, Sweep)
          actor.initialised(State(dict.new(), 0)) |> Ok
        })
        |> actor.named(name)
        |> actor.on_message(handle)
        |> actor.start
      process.send(done, Nil)
    })
  let monitor = process.monitor(starter)
  process.new_selector()
  |> process.select(done)
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
  process.demonitor_process(monitor)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Put(namespace, key, entry, reply) -> {
      let entries =
        dict.get(state.namespaces, namespace)
        |> result.unwrap(dict.new())
        |> sweep
        |> dict.delete(key)
      let entries = case dict.size(entries) >= capacity {
        True -> evict_oldest(entries)
        False -> entries
      }
      let entries = dict.insert(entries, key, #(state.writes, entry))
      process.send(reply, Nil)
      actor.continue(State(
        dict.insert(state.namespaces, namespace, entries),
        state.writes + 1,
      ))
    }
    Get(namespace, key, reply) -> {
      let found = lookup_live(state.namespaces, namespace, key)
      process.send(reply, found)
      actor.continue(state)
    }
    Remove(namespace, key, reply) -> {
      let entries =
        dict.get(state.namespaces, namespace)
        |> result.unwrap(dict.new())
        |> dict.delete(key)
      process.send(reply, Nil)
      actor.continue(
        State(
          ..state,
          namespaces: dict.insert(state.namespaces, namespace, entries),
        ),
      )
    }
    Sweep -> {
      let namespaces =
        dict.fold(state.namespaces, dict.new(), fn(kept, namespace, entries) {
          let entries = sweep(entries)
          case dict.is_empty(entries) {
            True -> kept
            False -> dict.insert(kept, namespace, entries)
          }
        })
      process.send_after(process.named_subject(owner_name()), sweep_ms, Sweep)
      actor.continue(State(..state, namespaces:))
    }
  }
}

fn lookup_live(
  namespaces: Dict(String, Dict(String, #(Int, Entry))),
  namespace: String,
  key: String,
) -> Result(Entry, Nil) {
  use entries <- result.try(dict.get(namespaces, namespace))
  use #(_, entry) <- result.try(dict.get(entries, key))
  use <- bool.guard(when: !live(entry.1), return: Error(Nil))
  Ok(entry)
}

fn sweep(entries: Dict(String, #(Int, Entry))) -> Dict(String, #(Int, Entry)) {
  dict.filter(entries, fn(_, ordered) {
    let #(_, #(_, deadline)) = ordered
    live(deadline)
  })
}

fn evict_oldest(
  entries: Dict(String, #(Int, Entry)),
) -> Dict(String, #(Int, Entry)) {
  let oldest =
    dict.fold(entries, Error(Nil), fn(oldest, key, ordered) {
      case oldest {
        Ok(#(order, _)) if order < ordered.0 -> oldest
        _ -> Ok(#(ordered.0, key))
      }
    })
  case oldest {
    Ok(#(_, key)) -> dict.delete(entries, key)
    Error(Nil) -> entries
  }
}

/// Asks the owner to sweep now, for this package's tests.
@internal
pub fn sweep_now() -> Nil {
  process.send(owner(), Sweep)
}

/// Whether the owner holds any entry of `namespace`, answered after every
/// message sent to it before, for this package's tests.
@internal
pub fn holds(namespace: String) -> Bool {
  case process.named(owner_name()) {
    Ok(pid) -> dict.has_key(get_state(pid).namespaces, namespace)
    Error(Nil) -> False
  }
}

@external(erlang, "sys", "get_state")
fn get_state(owner: process.Pid) -> State

/// The fixed name `albedo_process_memo`, so every caller finds one owner.
fn owner_name() -> process.Name(Message) {
  binary_to_atom("albedo_process_memo")
}

@external(erlang, "erlang", "binary_to_atom")
fn binary_to_atom(name: String) -> process.Name(Message)

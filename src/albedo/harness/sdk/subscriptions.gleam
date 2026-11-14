//// One-shot keyed wakeups. These carry no data and retain no event history.
////
//// A shared registry table maps each subscription to its notifier process.
//// Each notifier owns its registry entry and monitors the subscribing
//// process. The daemon observation bus is independent.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/result
import gleam/string

/// A subscription belongs to the process that creates it. Do not transfer it.
/// Closing it or owner death releases its registry entry and monitor.
pub opaque type Subscription {
  Subscription(
    owner: Pid,
    notifier: Pid,
    monitor: Monitor,
    wakes: Subject(Nil),
    id: Id,
  )
}

type Id =
  #(String, String, Reference)

/// Register before reading the state whose changes `publish` announces.
/// Namespaces must be stable extension identifiers, not dynamically made atoms.
/// Each call admits one subscription until wait, close, or owner death. There
/// is no global admission cap; callers must bound their concurrent requests.
pub fn subscribe(namespace: String, key: String) -> Subscription {
  let owner = process.self()
  let id = #(namespace, key, reference.new())
  let wakes = process.new_subject()
  let ready = process.new_subject()
  let notifier =
    process.spawn_unlinked(fn() {
      let owner_monitor = process.monitor(owner)
      registry_register(AlbedoSdkSubscriptions, id, process.self())
      process.send(ready, Nil)
      notify(owner_monitor, wakes)
      registry_forget(AlbedoSdkSubscriptions, id)
    })
  let monitor = process.monitor(notifier)
  let started =
    process.new_selector()
    |> process.select_map(ready, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, Error)
    |> process.selector_receive_forever
  case started {
    Ok(Nil) -> Subscription(owner, notifier, monitor, wakes, id)
    Error(down) -> panic as { "subscription failed: " <> string.inspect(down) }
  }
}

/// Wait at most `timeout` milliseconds, then close, including on timeout.
/// Wakeups coalesce. Re-read authoritative state after returning. Only the
/// subscribing process may call this, and timeout must be nonnegative.
pub fn wait(subscription: Subscription, timeout: Int) -> Nil {
  owned(subscription)
  case timeout >= 0 {
    True -> Nil
    False -> panic as "subscription wait timeout must be nonnegative"
  }
  let _ = process.receive(subscription.wakes, timeout)
  close(subscription)
}

/// Close without waiting. Returns after the notifier stops and any wake has
/// been removed from the caller's mailbox. Idempotent for its owner.
pub fn close(subscription: Subscription) -> Nil {
  owned(subscription)
  registry_forget(AlbedoSdkSubscriptions, subscription.id)
  // A fresh monitor also makes repeated close calls terminate immediately.
  let closing = process.monitor(subscription.notifier)
  signal(subscription.notifier, Close)
  process.new_selector()
  |> process.select_specific_monitor(closing, fn(_) { Nil })
  |> process.selector_receive_forever
  process.demonitor_process(subscription.monitor)
  // Only the notifier sends wakes. Its exit is ordered after its last wake,
  // so even a publisher racing the timeout cannot leave a stale message.
  let _ = process.receive(subscription.wakes, 0)
  Nil
}

/// Wake all current subscriptions in this namespace and key, at most once
/// each. Publish after committing state. Later subscribers see no past wake.
pub fn publish(namespace: String, key: String) -> Nil {
  let any = atom.create("_")
  let missing = atom.to_dynamic(atom.create("undefined"))
  case whereis(AlbedoSdkSubscriptions) == missing {
    // The table does not exist until the first subscription creates it.
    True -> []
    // The registry never deletes a table. The guard keeps a missing table
    // an empty answer, as before.
    False ->
      protect.attempt(fn() {
        match_object(AlbedoSdkSubscriptions, #(#(namespace, key, any), any))
      })
      |> result.unwrap([])
  }
  |> list.each(fn(entry) {
    // Taking admits at most one wake even with concurrent publishers.
    case take(AlbedoSdkSubscriptions, entry.0) {
      [#(_, notifier)] -> signal(notifier, Wake)
      _ -> Nil
    }
  })
}

/// Forward one wake to the owner, then wait for close or owner death.
fn notify(owner_monitor: Monitor, wakes: Subject(Nil)) -> Nil {
  case receive_signal(owner_monitor) {
    Woken -> {
      process.send(wakes, Nil)
      wait_closed(owner_monitor)
    }
    Closed | OwnerDown -> Nil
  }
}

fn wait_closed(owner_monitor: Monitor) -> Nil {
  case receive_signal(owner_monitor) {
    Closed | OwnerDown -> Nil
    Woken -> wait_closed(owner_monitor)
  }
}

type Event {
  Woken
  Closed
  OwnerDown
}

/// The next wake, close, or owner death. Publishers and the owner send the
/// bare atoms `wake` and `close`.
fn receive_signal(owner_monitor: Monitor) -> Event {
  let received =
    process.new_selector()
    |> process.select_specific_monitor(owner_monitor, fn(_) { Ok(OwnerDown) })
    |> process.select_other(fn(message) {
      case decode.run(message, atom.decoder()) {
        Ok(name) ->
          case atom.to_string(name) {
            "wake" -> Ok(Woken)
            "close" -> Ok(Closed)
            _ -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
    |> process.selector_receive_forever
  case received {
    Ok(event) -> event
    Error(Nil) -> receive_signal(owner_monitor)
  }
}

fn owned(subscription: Subscription) -> Nil {
  case subscription.owner == process.self() {
    True -> Nil
    False -> panic as "a subscription belongs to the process that created it"
  }
}

/// The registry table, the atom `albedo_sdk_subscriptions`.
type Table {
  AlbedoSdkSubscriptions
}

/// A message to a notifier, the atom `wake` or `close`.
type Signal {
  Wake
  Close
}

fn signal(notifier: Pid, message: Signal) -> Nil {
  let _ = send(notifier, message)
  Nil
}

@external(erlang, "erlang", "send")
fn send(pid: Pid, message: Signal) -> Signal

@external(erlang, "albedo_registry", "register")
fn registry_register(table: Table, id: Id, notifier: Pid) -> Nil

@external(erlang, "albedo_registry", "forget")
fn registry_forget(table: Table, id: Id) -> Nil

@external(erlang, "ets", "match_object")
fn match_object(
  table: Table,
  pattern: #(#(String, String, Atom), Atom),
) -> List(#(Id, Pid))

@external(erlang, "ets", "take")
fn take(table: Table, id: Id) -> List(#(Id, Pid))

/// The table's identifier, or `undefined` before the first subscription
/// creates it.
@external(erlang, "ets", "whereis")
fn whereis(table: Table) -> Dynamic
